# Halo

A small desktop AI chat app written in Zig. The UI uses [Gooey](https://github.com/duanebester/gooey) and replies come from the OpenAI API through [zigai-sdk](https://github.com/pandacover/zigai-sdk), streamed into the window as they arrive.

## Features

- One window with the conversation, an input box and a Send button.
- Press Enter or click Send to send.
- Replies stream in as they arrive, and the view follows the newest text.
- The whole conversation is sent each time, so the model remembers earlier messages.

## Requirements

- Zig 0.17.1 or newer (needed by zigai-sdk).
- Windows (64-bit) or macOS 14 or newer. Linux is not supported yet.

## Run

```sh
export OPENAI_API_KEY=sk-...        # PowerShell: $env:OPENAI_API_KEY = "sk-..."
zig build run
```

Optional settings:

- `HALO_MODEL` picks the model (default `gpt-4o-mini`).
- `OPENAI_BASE_URL` points at any OpenAI-compatible server.
- On Windows, `zig build run -Dwindows-renderer=dx11` uses Direct3D 11 instead of Vulkan.
