# Halo

A small desktop AI chat app written in Zig. The UI uses [Capy](https://github.com/capy-ui/capy) and replies come from the OpenAI API through [zigai-sdk](https://github.com/pandacover/zigai-sdk), streamed into the window as they arrive.

## Features

- One window with the conversation, an input box and a Send button.
- Press Enter or click Send to send.
- Replies stream in word by word.
- The whole conversation is sent each time, so the model remembers earlier messages.

## Requirements

- Zig 0.17.1 or newer (needed by zigai-sdk).
- Linux with GTK 4 (on Debian/Ubuntu: `sudo apt install libgtk-4-dev`).

## Run

```sh
export OPENAI_API_KEY=sk-...
zig build run
```

Optional settings:

- `HALO_MODEL` picks the model (default `gpt-4o-mini`).
- `OPENAI_BASE_URL` points at any OpenAI-compatible server.

## About `vendor/capy`

Upstream Capy supports Zig up to 0.15.2, but zigai-sdk needs Zig 0.17.1. So this repo carries a trimmed copy of Capy ported to Zig 0.17.1. See [vendor/capy/HALO.md](vendor/capy/HALO.md) for what changed.
