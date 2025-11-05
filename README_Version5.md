```markdown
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
```