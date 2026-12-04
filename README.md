# Halo

A small desktop AI chat app written in Zig. The UI uses [Gooey](https://github.com/duanebester/gooey) and replies come from the OpenAI API through [zigai-sdk](https://github.com/pandacover/zigai-sdk), streamed into the window as they arrive.

## Features

- Sidebar with threads, thread search, a new thread button and a profile pill that opens Settings.
- Your messages sit in a bubble on the right; replies are plain text.
- The composer grows with each line. Enter sends, Shift+Enter adds a line, and the stop icon cancels a reply.
- A model and effort selector sits under the composer. Effort is sent only to o-series models.
- Light and Dark themes, three font sizes, and a sidebar toggle in Settings. Ctrl+B (Cmd+B on macOS) shows or hides the sidebar, and Ctrl+N (Cmd+N) starts a new thread. While the sidebar is hidden, a narrow strip keeps New thread and Settings in reach.
- Sign in with ChatGPT to use your ChatGPT plan, or paste an OpenAI API key.

## Requirements

- Zig 0.17.1 or newer (needed by zigai-sdk).
- Windows (64-bit) or macOS 14 or newer. Linux is not supported yet.

## Run

```sh
zig build run
```

Open Settings from the profile pill and choose **Sign in with ChatGPT**, or paste an API key. OpenAI allows ChatGPT sign-in for personal and open-source apps. Sign-in files live in `~/Library/Application Support/Halo` (macOS) or `%APPDATA%\Halo` (Windows).

Optional environment variables:

- `OPENAI_API_KEY` sets the API key at startup.
- `HALO_MODEL` picks the starting model by id, such as `gpt-4.1`.
- `OPENAI_BASE_URL` points API key requests at any OpenAI-compatible server.
- On Windows, `zig build run -Dwindows-renderer=dx11` uses Direct3D 11 instead of Vulkan.
