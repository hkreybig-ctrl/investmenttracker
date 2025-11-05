#!/usr/bin/env bash
set -e

ROOT_DIR="investmenttracker1.2"
mkdir -p "$ROOT_DIR/templates"

echo "Creating project in ./$ROOT_DIR ..."

cat > "$ROOT_DIR/tracker_app.py" <<'PY'
from fastapi import FastAPI, Request, Form
from fastapi.responses import HTMLResponse, RedirectResponse
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates
from pydantic import BaseModel
import os
import asyncio
import httpx
import aiosqlite
from dotenv import load_dotenv
from typing import List, Dict, Any
from datetime import datetime, timezone

load_dotenv()

DB_PATH = os.getenv("TRACKER_DB", "tracker.db")
QUIVER_API_KEY = os.getenv("QUIVER_API_KEY")
FMP_API_KEY = os.getenv("FMP_API_KEY")
DISCORD_WEBHOOK = os.getenv("DISCORD_WEBHOOK_URL")
POLL_INTERVAL = int(os.getenv("POLL_INTERVAL_SECONDS", "30"))

# All available people to track
AVAILABLE_PEOPLE = [
    # Lawmakers
    "Nancy Pelosi", "Michael McCaul", "Ro Khanna", "Brian Higgins", "David Rouzer",
    "Daniel Goldman", "Josh Gottheimer", "John Curtis", "Susie Lee", "Kevin Hern",
    # Major investors / funds
    "Warren Buffett", "Michael Burry", "Bill Ackman", "Carl Icahn", "George Soros",
    "Steve Cohen", "Ken Griffin", "David Tepper"
]

user_selected_people: List[str] = []

QUIVER_CONGRESS_URL = "https://api.quiverquant.com/beta/historical/congresstrading"
FMP_13F_URL = "https://financialmodelingprep.com/api/v4/institutional-ownership-filings"

app = FastAPI(title="PTR & Investor Tracker App")
# If you add static files, create the "static" directory; otherwise this is harmless
app.mount("/static", StaticFiles(directory="static"), name="static")
templates = Jinja2Templates(directory="templates")


class Filing(BaseModel):
    id: str
    person: str
    ticker: str
    side: str
    amount: str
    reported_date: str
    source: str


async def init_db():
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute(
            """
            CREATE TABLE IF NOT EXISTS filings (
                id TEXT PRIMARY KEY,
                person TEXT,
                ticker TEXT,
                side TEXT,
                amount TEXT,
                reported_date TEXT,
                source TEXT,
                seen_at TEXT
            )
            """
        )
        await db.commit()


async def send_notifications(new_filings: List[Dict[str, Any]]):
    if not DISCORD_WEBHOOK or not new_filings:
        return
    msg_lines = [
        f"{f['reported_date']} | {f['person']} | {f['ticker']} | {f['side']} | {f['amount']}"
        for f in new_filings
    ]
    msg = "**New Public Filings Detected**\n" + "\n".join(msg_lines)
    async with httpx.AsyncClient() as client:
        try:
            await client.post(DISCORD_WEBHOOK, json={"content": msg})
        except Exception:
            # Don't crash the poll loop on notification failure
            pass


async def store_new_entries(new_filings: List[Dict[str, Any]]):
    async with aiosqlite.connect(DB_PATH) as db:
        for f in new_filings:
            try:
                await db.execute(
                    "INSERT INTO filings (id, person, ticker, side, amount, reported_date, source, seen_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                    (
                        f["id"],
                        f["person"],
                        f["ticker"],
                        f["side"],
                        f["amount"],
                        f["reported_date"],
                        f["source"],
                        datetime.now(timezone.utc).isoformat(),
                    ),
                )
                await db.commit()
            except aiosqlite.IntegrityError:
                # already exists
                continue
    await send_notifications(new_filings)


async def fetch_quiver_filings():
    if not QUIVER_API_KEY or not user_selected_people:
        return []
    headers = {"Authorization": f"Token {QUIVER_API_KEY}"}
    async with httpx.AsyncClient(timeout=15) as client:
        try:
            res = await client.get(QUIVER_CONGRESS_URL, headers=headers)
            res.raise_for_status()
            data = res.json()
        except Exception:
            return []
    filings = []
    for i in data:
        person = i.get("representative", "") or i.get("member", "")
        if not any(p.lower() in person.lower() for p in user_selected_people):
            continue
        fid = i.get("transaction_id") or f"{person}_{i.get('ticker','')}_{i.get('date','')}"
        filings.append(
            {
                "id": str(fid),
                "person": person,
                "ticker": i.get("ticker", ""),
                "side": (i.get("type", "") or "").lower(),
                "amount": i.get("amount", "") or i.get("range", ""),
                "reported_date": i.get("date", ""),
                "source": QUIVER_CONGRESS_URL,
            }
        )
    return filings


async def fetch_investor_filings():
    if not FMP_API_KEY or not user_selected_people:
        return []
    async with httpx.AsyncClient(timeout=15) as client:
        try:
            res = await client.get(f"{FMP_13F_URL}?apikey={FMP_API_KEY}")
            res.raise_for_status()
            data = res.json()
        except Exception:
            return []
    filings = []
    for i in data:
        name = i.get("name", "")
        if not any(p.lower() in name.lower() for p in user_selected_people):
            continue
        fid = i.get("cik") or f"{name}_{i.get('symbol','')}_{i.get('filingDate','')}"
        filings.append(
            {
                "id": str(fid),
                "person": name,
                "ticker": i.get("symbol", ""),
                "side": "hold",
                "amount": str(i.get("value", "")),
                "reported_date": i.get("filingDate", ""),
                "source": FMP_13F_URL,
            }
        )
    return filings


async def poll_sources():
    await init_db()
    while True:
        try:
            congress = await fetch_quiver_filings()
            investors = await fetch_investor_filings()
            all_data = congress + investors
            new_data = []
            async with aiosqlite.connect(DB_PATH) as db:
                for f in all_data:
                    cur = await db.execute("SELECT 1 FROM filings WHERE id = ?", (f["id"],))
                    if not await cur.fetchone():
                        new_data.append(f)
            if new_data:
                await store_new_entries(new_data)
        except Exception as e:
            print("Polling error:", e)
        await asyncio.sleep(POLL_INTERVAL)


@app.on_event("startup")
async def startup_event():
    run_poller = os.getenv("RUN_POLLER", "true").lower() in ("1", "true", "yes")
    if run_poller:
        # start background polling task
        asyncio.create_task(poll_sources())


@app.get("/", response_class=HTMLResponse)
async def select_names(request: Request):
    return templates.TemplateResponse("select_names.html", {"request": request, "available": AVAILABLE_PEOPLE})


@app.post("/set_names")
async def set_names(request: Request, selected: List[str] = Form(...)):
    global user_selected_people
    user_selected_people = selected
    return RedirectResponse(url="/dashboard", status_code=303)


@app.get("/dashboard", response_class=HTMLResponse)
async def dashboard(request: Request):
    await init_db()
    async with aiosqlite.connect(DB_PATH) as db:
        cur = await db.execute(
            "SELECT person, ticker, side, amount, reported_date, source FROM filings ORDER BY seen_at DESC LIMIT 50"
        )
        rows = await cur.fetchall()
    return templates.TemplateResponse("dashboard.html", {"request": request, "rows": rows, "selected": user_selected_people})
PY

cat > "$ROOT_DIR/templates/select_names.html" <<'HTML'
<!doctype html>
<html>
<head>
  <meta charset="utf-8"/>
  <title>Select People to Track</title>
  <style>
    body { font-family: Arial, sans-serif; padding: 20px; }
    .person { margin: 6px 0; }
    .submit { margin-top: 12px; }
  </style>
</head>
<body>
  <h1>Select people to follow</h1>
  <form action="/set_names" method="post">
    {% for p in available %}
      <div class="person">
        <label>
          <input type="checkbox" name="selected" value="{{ p }}">
          {{ p }}
        </label>
      </div>
    {% endfor %}
    <div class="submit">
      <button type="submit">Save selection and go to dashboard</button>
    </div>
  </form>
</body>
</html>
HTML

cat > "$ROOT_DIR/templates/dashboard.html" <<'HTML'
<!doctype html>
<html>
<head>
  <meta charset="utf-8"/>
  <title>Investor / PTR Dashboard</title>
  <style>
    body { font-family: Arial, sans-serif; padding: 20px; }
    table { border-collapse: collapse; width: 100%; }
    th, td { border: 1px solid #ddd; padding: 8px; }
    th { background: #f5f5f5; }
  </style>
</head>
<body>
  <h1>Dashboard</h1>
  <p>Tracking: {% if selected %}{{ selected | join(", ") }}{% else %}No one selected{% endif %}</p>
  <p><a href="/">Change selection</a></p>
  <table>
    <thead>
      <tr>
        <th>Reported Date</th>
        <th>Person</th>
        <th>Ticker</th>
        <th>Side</th>
        <th>Amount</th>
        <th>Source</th>
      </tr>
    </thead>
    <tbody>
      {% for row in rows %}
      <tr>
        <td>{{ row[4] or "" }}</td>
        <td>{{ row[0] or "" }}</td>
        <td>{{ row[1] or "" }}</td>
        <td>{{ row[2] or "" }}</td>
        <td>{{ row[3] or "" }}</td>
        <td><a href="{{ row[5] }}" target="_blank">source</a></td>
      </tr>
      {% else %}
      <tr><td colspan="6">No filings found yet.</td></tr>
      {% endfor %}
    </tbody>
  </table>
</body>
</html>
HTML

cat > "$ROOT_DIR/requirements.txt" <<'TXT'
fastapi
uvicorn[standard]
httpx
aiosqlite
python-dotenv
jinja2
pydantic
feedparser
TXT

cat > "$ROOT_DIR/README.md" <<'MD'
# investmenttracker1.2

A small FastAPI app that tracks public filings from lawmakers (PTRs) and institutional investors (13F filings) using QuiverQuant and FinancialModelingPrep APIs.

Features:
- Choose which people to follow via a simple web UI
- Polls QuiverQuant and FinancialModelingPrep for new filings
- Stores seen filings in a SQLite DB
- Optional Discord webhook notifications for new filings

Quickstart:
1. Create a .env file with:
   - QUIVER_API_KEY=your_quiver_api_key
   - FMP_API_KEY=your_financial_modeling_prep_api_key
   - DISCORD_WEBHOOK_URL=your_discord_webhook (optional)
   - TRACKER_DB=tracker.db (optional)
2. Install dependencies:
   pip install -r requirements.txt
3. Run locally:
   uvicorn tracker_app:app --host 0.0.0.0 --port 8000 --reload

Deploy to Render:
- Create a public GitHub repo named `investmenttracker1.2` and push this code.
- In Render, create a Web Service and use the start command:
    uvicorn tracker_app:app --host 0.0.0.0 --port $PORT
- Add required environment variables in the Render dashboard:
  QUIVER_API_KEY, FMP_API_KEY, DISCORD_WEBHOOK_URL (optional).
- Important: SQLite is ephemeral on many platforms; use Render Persistent Disk or change to Postgres.

Notes:
- Do not commit your .env file or API keys to the repository.
- Adjust POLL_INTERVAL_SECONDS in environment variables if you want slower/faster polling.
MD

cat > "$ROOT_DIR/.env.example" <<'ENV'
# Copy this to .env (DO NOT commit .env to git)
QUIVER_API_KEY=your_quiver_api_key
FMP_API_KEY=your_financial_modeling_prep_api_key
DISCORD_WEBHOOK_URL=your_discord_webhook_url_optional
TRACKER_DB=tracker.db
POLL_INTERVAL_SECONDS=30
RUN_POLLER=true
ENV

cat > "$ROOT_DIR/LICENSE" <<'LIC'
MIT License

Copyright (c) 2025 hkreybig-ctrl

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
LIC

cat > "$ROOT_DIR/.gitignore" <<'GI'
# Generic
.DS_Store
Thumbs.db
.env
.vscode/
.idea/
*.log

# Python
__pycache__/
*.py[cod]
*.egg-info/
venv/
.env

# SQLite DB
*.db
GI

cat > "$ROOT_DIR/render.yaml" <<'RND'
services:
  - type: web
    name: investmenttracker1.2
    env: python
    region: oregon
    buildCommand: pip install -r requirements.txt
    startCommand: uvicorn tracker_app:app --host 0.0.0.0 --port $PORT
    envVars:
      - key: QUIVER_API_KEY
        fromDatabase: false
      - key: FMP_API_KEY
        fromDatabase: false
      - key: DISCORD_WEBHOOK_URL
        fromDatabase: false
      - key: TRACKER_DB
        fromDatabase: false
      - key: POLL_INTERVAL_SECONDS
        fromDatabase: false
    plan: free
RND

cat > "$ROOT_DIR/Procfile" <<'PROC'
web: uvicorn tracker_app:app --host 0.0.0.0 --port $PORT
PROC

echo "Created files. You can now:"
echo "1) Zip the folder and upload to GitHub web UI, or"
echo "2) cd $ROOT_DIR && git init && git add . && git commit -m 'Initial import' && git branch -M main &&"
echo "   # then add remote and push (see README for commands)."
echo "3) Or run: zip -r ../${ROOT_DIR}.zip . && open ../${ROOT_DIR}.zip  (or find the zip in parent directory)."

echo "Done."