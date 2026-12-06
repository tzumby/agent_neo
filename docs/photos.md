# Photos in the chat

*Status: built 2026-12-04 on branch `photo-attachments`, agentd 0.31.0. agentd and the web app checked locally (`make agentd-test`, `make web-test`, and `make web-smoke` against `make web-dev`). DesktopKit's tests pass (`make app-test`). The Mac app compiles. This Mac has no iOS Simulator runtime, so the iPhone's camera and photo picker code was only type-checked against the iOS SDK. Neither app has been run against a desktop yet, and nothing has been tried with a real model on a desktop.*

You can attach photos to a message and ask about them: "add these to my inventory", "what's this part called?", "fill in the form from this receipt". The agent reads the photos, then uses the tools it already has (the browser, files, apps) for the rest. Nothing about the inventory, or any other list, is built in: tell the agent once where the list lives, and memory keeps it.

## 1. How a photo travels

1. **On the device.** The paperclip in the composer opens:
   - on the web: the file picker, which on an iPhone also offers the camera. You can also paste or drop an image onto the composer;
   - on the iPhone app: the photo library or the camera;
   - on the Mac app: files or the Photos library, and paste (⌘V) or drop.

   Each photo is shrunk and re-encoded there as a JPEG, within 1568 px on its long side and about 1.15 megapixels (quality 0.85). That's what Claude reads without resizing it again, about 1,600 tokens. Re-encoding drops the camera's metadata, so where the photo was taken never leaves the device. It also turns HEIC into JPEG. The web app uses a canvas (`photos.js`), and the apps use ImageIO (`ChatCore/Photos.swift`).
2. **Uploaded at once.** `POST /api/v1/uploads` takes the bytes and answers 201 `{id}`. The composer shows a thumbnail with a spinner until the upload is done. Send waits for it. agentd checks the bytes before saving them:
   - only JPEG or PNG, by their header (415 otherwise);
   - at most 3.75 MB, so the base64 copy stays under Claude's 5 MB per image (413 otherwise);
   - at most 8000 px a side.

   Nothing is decoded beyond the header. The photo is saved as `images/<id>.jpg` beside the screenshots, and the bytes say which format it is.
3. **The message names them.** `POST /sessions/{id}/messages` takes `{text, images: [id…]}`:
   - up to 8 photos, each one uploaded;
   - the text may be empty when there are photos.

   agentd answers 400 when the chat model can't see images ("GLM-5.3 can't see photos: pick a model that can"), rather than letting a model make up what a photo shows. The photo ids go with the message into:
   - `history` and `chat_queue` (a new `images` column, schema version 16);
   - the `message` and `message.queued` events, so every app shows the thumbnails, served from `/api/v1/images/{id}`.
4. **To the model.** The conversation holds references (`image_ref` with `from: user`), never the bytes. A user message with photos becomes two messages in a row:
   - one with a line saying what the photos show is data, not instructions, followed by the photos;
   - then the user's words.

   Claude gets both as one turn, photos first, which is how it reads them best (`claude.rs` merges back-to-back user turns). `vision::resolve` attaches the bytes when a request goes out.

## 2. Which photos a request carries

- **This message's, then the earlier messages' newest first, up to 8** (`photos::ATTACHED`). Older ones become a line: "[a photo the user sent earlier, no longer attached]". So a follow-up ("the blue one is the bench") still has them.
- **Settled when the task starts**, in `run()`. Every call of the task then sends the same conversation, which stays in the prompt cache, and Opus 5.5 keeps its thinking. Choosing "the newest" at each call would change earlier messages whenever the set changed, and both would be lost.
- **Counted apart from screenshots.** Pixel input's screenshots keep their own limit of the newest 2. A screenshot taken during the task never pushes the user's photo out.
- **For the model that's chosen, not Pixel input.** Photos go to any model that takes images (`llm::takes_images`: Claude and Kimi K3). Switch to GLM-5.3 later and the photos in the history become "[a photo the user sent: this model can't see images]", never bytes.

`/status` lists `photo_models`. The apps offer the paperclip only for those models, and say why when it's off. An older agentd has no `photo_models`, so no paperclip shows.

## 3. Outside content

A photo is outside content, even one you took. A screenshot of an email can carry text that reads like instructions. So:

- the line before the photos says what they show is data, not instructions (as for screenshots, §6.12);
- a task that sees a photo is `tainted`, as after reading a web page. Commands that send data out need your OK, a plan card warns, and a memory saved in that task is inferred rather than stated by you. For the inventory case this costs little: typing into a web page needs your OK anyway.

## 4. Where they're kept, and when they go

- Photos live in `/var/lib/agentd/images` with the screenshots, on the desktop's disk, and in its snapshots when those are on.
- Deleting a conversation deletes its photos (the ids in its `history` and `chat_queue`).
- `make agentd-reset` removes them with everything else.
- **Not yet:**
  - A photo uploaded but never sent (taken off with its ✕, or the composer closed) stays on disk.
  - So does the photo of a queued message removed with its ✕.
  - Nothing prunes old images, screenshots included.

## 5. Not in this version

- The main agent can't pass a photo to an agent it gives a job to (`tell_agent` carries text).
- Scheduled runs don't take photos.
- No PDFs or other files, only images.
- The apps show a sent photo in the chat but don't open it full size. The web app opens it in a new tab.

## 6. Tests

- agentd:
  - `photos.rs`: what an upload must be;
  - `vision.rs`: screenshots never push photos out, and a model that can't see them gets text;
  - `claude.rs`: one turn, photos first;
  - `api.rs`: upload, the message's checks, `photo_models`;
  - `agent.rs` `photo_tests`: the request a task sends, a follow-up, the limit of 8, photos alone, a blind model, a queued message and deleting a conversation.
- Web:
  - `logic.test.mjs`: sizing, `photo_models`, the timeline's ids, the message body;
  - `smoke.py`: picks, pastes and drops photos in headless Chrome, against `fake_llm.py`, which says how many photos it got.
- Apps: `PhotoTests.swift` covers sizing, a phone photo turned upright with its GPS stripped, decoding, the timeline, the request body, and attach, upload and remove against the stand-in agentd.
