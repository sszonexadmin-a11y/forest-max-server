# Forest Max — Relay Server

Godot 4.3 headless WebSocket relay server for the Forest Max game.
Players connect as clients; the server keeps rooms (world seed + block edits + player positions).

## Deploy (Render, free)

1. Create a **Web Service** from this repo (Runtime: **Docker**, Region: **Singapore**, Plan: Free).
2. Set environment variables:
   - `SUPABASE_URL` = `https://qbqaqnhqdgvimpxxvrhc.supabase.co`
   - `SUPABASE_KEY` = your Supabase publishable/anon key
3. Wait for build. Logs should show:
   ```
   [Net] account login is REQUIRED (Supabase)
   [Net] Forest Max relay server listening on port 10000 (ws)
   ```
4. In the game, set `GAME_SERVER` in `scripts/sup.gd` to `wss://<your-service>.onrender.com` and rebuild the APK.

> Render free services sleep after 15 min idle — first join takes 30–50 s to wake up.

## Run locally

```bash
godot --headless --path . -- --server --port=9080
```

With Supabase auth:

```bash
SUPABASE_URL=https://xxxx.supabase.co SUPABASE_KEY=your-key godot --headless --path . -- --server
```

## Files

- `net.gd` — relay server + client networking (autoload `Net`)
- `worlds.gd` — world list / preferences helpers
- `server.tscn` — main scene (server starts from the autoload)
- `project.godot` — Godot 4.3 project
- `Dockerfile` — Ubuntu + Godot 4.3, runs the server headless
