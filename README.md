# Math Buddy (Shareable Full App)

A shareable GCSE-style maths learning app with:
- guest mode (no sign-in required)
- optional account sign-in (`name + email + password`)
- backend storage in SQLite
- adaptive question selection based on weak topics
- year-scoped GCSE practice for Years 9, 10, and 11
- GCSE tier targeting (`foundation`, `higher`, or `mixed`)
- difficulty selection (`low`, `medium`, `high`, or `adaptive`)
- practice + exam modes
- timer controls
- full worked solutions + tutor explanations + visual aids
- voice tutor explanations
- voice tutor narration (strategy + steps + final check)
- recent question history (last 5) with reopen
- optional online question source integration

## Run
1. Open terminal in `/Users/simonlandsman/Documents/codex projects`
2. Start the server:

```bash
/Users/simonlandsman/Documents/codex\ projects/start.sh
```

3. Open [http://localhost:4567](http://localhost:4567)
4. Click `Use without sign-in` and start a session.
5. Optional: create account/sign in if you want named credentials.
6. Admin dashboard: [http://localhost:4567/admin.html](http://localhost:4567/admin.html)

Optional custom host/port:

```bash
HOST=0.0.0.0 PORT=8080 /Users/simonlandsman/Documents/codex\ projects/start.sh
```

## Data Storage
- SQLite DB: `/Users/simonlandsman/Documents/codex projects/data/math_buddy.db`
- Optional source list: `/Users/simonlandsman/Documents/codex projects/question_sources.json`

## Share Publicly (Simplest: Render)
1. Push this folder to a GitHub repository.
2. In Render, create a new Blueprint and select that repository.
3. Render will read `/Users/simonlandsman/Documents/codex projects/render.yaml`.
4. Set `ADMIN_KEY` in Render environment variables to a strong secret.
5. Deploy. You will get a public URL (for example `https://your-app.onrender.com`).

Important:
- `render.yaml` uses a persistent disk at `/app/data` so user accounts/history are kept.
- Admin page will be at `https://your-app.onrender.com/admin.html`.
- Open admin page and enter `ADMIN_KEY` to see who is logged in and app usage.

## API Endpoints
- `POST /api/auth/guest`
- `POST /api/auth/signup`
- `POST /api/auth/login`
- `POST /api/auth/logout`
- `GET /api/me`
- `GET /api/settings`
- `POST /api/settings`
- `GET /api/progress`
- `GET /api/history?limit=5`
- `GET /api/questions/next?year=9&subject=maths&focus=mixed&mode=practice`
  - supports optional `tier=mixed|foundation|higher`
  - supports optional `topic=mixed|Algebra|...`
- `POST /api/attempts`
- `GET /api/admin/overview` (requires `X-Admin-Key` header)

## Optional Online Question Source
Inside the app, set `Question API URL` in session settings, or put URLs in:

`/Users/simonlandsman/Documents/codex projects/question_sources.json`

Example:

```json
[
  {
    "name": "my-source",
    "url": "https://example.com/questions"
  }
]
```

Each URL should return:

```json
{
  "questions": [
    {
      "prompt": "Solve: 2x + 3 = 11",
      "answer": 4,
      "topic": "Algebra",
      "type": "core",
      "minYear": 8,
      "difficulty": 2,
      "steps": ["Subtract 3 from both sides", "Divide by 2"],
      "explanation": "Isolate x by reversing operations."
    }
  ]
}
```

If network fetch fails, the app automatically falls back to local GCSE-style generated questions.

## Notes
- This version is production-style architecture, but still a v1:
  - no email verification
  - no password reset flow
  - no HTTPS termination (for deployment, place behind Nginx/Cloudflare)
- For internet sharing, deploy this folder on a server and run `server.rb` as a service.
