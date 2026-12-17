---
name: v2t-notes-receiver
description: >
  Set up somewhere for the notes v2t's iPhone app sends (Settings › Notes › Send notes) to land, so an
  agent can read them: a small receiver on this computer, put online, plus a QR code that sets the
  phone up in one scan. Also covers sending notes to Zapier, Make, n8n or Home Assistant instead. Use
  for "send my v2t notes to my agent", "set up Send notes", "where do my voice notes go", "receive
  notes from v2t", or when a user asks how their agent can read the notes they record on the iPhone.
allowed-tools:
  - Bash
  - Read
---

# Receive v2t's notes

v2t on the iPhone posts each saved note to one `https` link: `{"id": "<UUID>", "date": "2026-12-17T08:13:09Z",
"text": "…"}`, plus `"test": true` on the test it sends when the link is set. The key, if any, lives inside the link.
Recordings never leave the phone. v2t retries until it gets a `2xx`, so a note can arrive twice with the same `id`.

## Pick the route

| The user wants | Route |
|---|---|
| Notes in an agent on this computer | **Receiver** below |
| Notes in email, Slack, Notion, a sheet, with no computer on | A Zapier, Make or n8n webhook, or a Home Assistant webhook: create the webhook there, then paste its link into **Send notes**. Their links already carry the key. Done. |

## Receiver

The script is `scripts/receive_notes.py` next to this file, standard-library Python 3.9 or newer. It keeps each note
as `~/.v2t/notes/<date>-<id>.json` and makes its key in `~/.v2t/notes/.key` the first time.

1. **Start it**, in the background so it outlives the session:
   `mkdir -p ~/.v2t && nohup python3 <skill>/scripts/receive_notes.py serve > ~/.v2t/notes-receiver.log 2>&1 &`
   It listens on `127.0.0.1:8879` (`--port` to change). For a receiver that survives a restart, make it a LaunchAgent
   (macOS) or a systemd user service with the same command. Done when the log says `listening`.
2. **Put it online.** The phone is often off the home network, so the address must be public and `https`:
   - Tailscale: `tailscale funnel --bg 8879`. The address is `https://<machine>.<tailnet>.ts.net`
     (`tailscale funnel status` shows it). Funnel must be allowed in the tailnet's access controls.
   - Cloudflare: a named tunnel to `http://127.0.0.1:8879`. A quick tunnel (`cloudflared tunnel --url …`) gets a new
     address each run, which breaks the phone's link.
   Done when `curl -s -o /dev/null -w '%{http_code}' -X POST <address>/v2t/wrong` prints `401`.
3. **Set up the phone.** `python3 <skill>/scripts/receive_notes.py link <address>` prints two lines: the link v2t
   posts to, and a `v2t://send-notes?link=…` setup link. Show the setup link as a QR code in the terminal with
   `uvx --from qrcode qr "<setup link>"` and have the user scan it with the iPhone camera: v2t asks, fills the link in
   and sends a test. Pasting the first line into **Settings › Notes › Send notes** works too. Both lines hold the
   key: never paste them into a chat, issue or screenshot. Done when v2t shows **Connected** and the log says
   `a test note arrived`.
4. **Read the notes.** New notes are new files in `~/.v2t/notes/`; sort by name for date order. Tell the user's agent
   where they are (its instruction file, or a skill of theirs that acts on new notes).

To change the key, delete `~/.v2t/notes/.key`, restart the receiver, and scan a new code: the old link then gets `401`.
