# Kindlerino

Twitch chat on your e-reader: a small [Chatterino](https://chatterino.com)-style
chat client for [KOReader](https://github.com/koreader/koreader).

| Chat | Channel tabs open |
| --- | --- |
| ![Kindlerino chat window](screenshots/chat.png) | ![Kindlerino with the channel tabs open](screenshots/tabs.png) |

*Pictures are rendered from the plugin's drawing code with made-up names and
messages; fonts and spacing on a device will differ a little.*

> **Read this before logging in.** A login token works like a password for your
> chat: anyone who has it can write as you. The site recommended for making one
> is a third party. See [Logging in](#logging-in-only-needed-to-send). Reading
> chat needs no token at all.

## Install
1. On this page, tap **Code > Download ZIP** and unzip it. Rename the folder from
   `kindlerino.koplugin-main` to `kindlerino.koplugin` (KOReader only loads
   folders ending in `.koplugin`), then copy it to `koreader/plugins/`.
2. Restart KOReader.
3. Open the top menu, then Tools > Kindlerino > Open chat (below "More tools").
4. Tap **≡ > Add channel**.

You can also assign "Open Kindlerino" to a gesture.

## Using it
| Control | What it does |
| --- | --- |
| Arrow in the top bar | Open or close the channel tabs. Your choice is remembered. |
| Tabs | Switch channel. A channel starts receiving chat when you first open its tab; faint tabs are not connected yet. |
| + tab | Add a channel and switch to it |
| Channel name | Title, category, viewers, uptime, followers, chat rules and more |
| Mentions | Messages from opened channels that name you or match your highlight words |
| Tap a name | Reply, mention, copy message or name, history, ignore. Holding a message does the same. |
| Write a message… | Send. Also accepts /me, /join, /part, /ignore, /unignore, /clear |
| Emotes | Emote picker |
| ≡ | Add or leave a channel, search, recent messages, chat settings, close |
| Swipe down / up | Older / newer messages. **↓ Live** returns to the live page. |

Chat fills the screen from the top, then clears and starts again.
Badges: [B] broadcaster, [M] moderator, [V] VIP, [S] subscriber.

## Settings
- **In chat (≡ > Chat settings):** text size, spacing, timestamps, badges, name
  colors (black and light gray in turn), 12- or 24-hour clock, emote colons,
  update speed, flash refresh, highlight words and unignore.
- **Kindlerino menu:** account and typing options.

With **Emote colons** on, emotes show as `:KEKW:` on screen. Your messages are
sent without the colons.

## Typing
In the suggestion row, emotes are marked with a colon (`:KEKW`); the colon is
not typed into your message.

- **Autocorrect:** common typos and contractions are fixed when you type a space.
  Tap **↶** to get your word back; it is then left alone until KOReader restarts.
- **Suggestions:** the row above the message box offers up to three matches.
  Two letters match the start of an emote name, in any case. `:kek` searches
  anywhere in names, and `@` completes chatters. Your recent emotes come first,
  then ones seen in chat.
- **Words:** from two letters, common English words fill the places emotes leave. Emotes
  never take more than two, so the third is always for spelling. Words match
  your capitals. The 50,000-word list downloads once (about 600 KB).
  It is [FrequencyWords](https://github.com/hermitdave/FrequencyWords) by
  Hermit Dave, CC BY-SA 4.0.
- **Emotes** opens the full list (7TV, BTTV, FFZ and your recent picks).

Each of these can be turned off in the Kindlerino menu.

## Logging in (only needed to send)
Reading works without an account. To send, you need a user access token with
the scopes `chat:read` and `chat:edit`. You don't need to register your own
Twitch app.

1. On a phone or computer, open https://twitchtokengenerator.com, where you can
   pick which permissions the token gets. It is a third-party site, not run by
   Twitch.
2. Select `chat:read` and `chat:edit`, generate the token and sign in.
3. Copy the **Access Token** (not the refresh token or client ID).
4. On the e-reader, open **Tools > Kindlerino > Account > Log in with token**.

**How to get a token** in the same menu repeats these steps and can show a QR
code for the site. To avoid typing the token, put it in a text file at
`koreader/settings/twitch_token.txt` instead. The next time the plugin reads it,
it encrypts the token and deletes the file.

The viewer count in the channel bar appears only when you are logged in.

### Token safety
- **Treat the token like a password.** With `chat:read` and `chat:edit`, anyone
  who has it can read chat and send messages as you. Extra permissions you add
  let them do more, so only pick what you need.
- **The token site is a third party.** twitchtokengenerator.com is not run by
  Twitch or by this project, and it handles your token when creating it. I can't
  vouch for how it stores or uses it. Use it at your own risk, or make a token
  another way, such as with the
  [Twitch CLI](https://dev.twitch.tv/docs/cli/token-command/).
- **How it is stored.** The token is encrypted on the e-reader, never saved as
  plain text. There are two levels:
  - *Default:* the key is a random file (`koreader/settings/kindlerino.key`)
    next to the settings. Opening or sharing the settings file does not reveal
    the token, but someone with your device, or with both files, can recover it.
  - *Passphrase lock* (**Account > Lock token with a passphrase**): the key
    comes from a passphrase that is not stored. You type it once after KOReader
    starts. Use a long one; a short one can be guessed by someone with a copy of
    the file. If you forget it, log out and make a new token.

  While KOReader is running and unlocked, the token is in memory. This code has
  not had an independent security review.
- **To cancel a token**, go to https://www.twitch.tv/settings/connections and
  disconnect the app that made it. Do this if you lose the device or think the
  token leaked. **Log out** only removes it from the e-reader.
- Kindlerino sends the token only to Twitch, over a connection whose
  certificate it checks. Leave the unsafe certificate option off.

Tokens expire; get a new one if Twitch rejects the login.

Pinned messages show in the channel details only if you are the streamer or a
moderator there **and** the token also has `moderator:read:chat_messages`.

## Certificates
Before sending your token, the plugin checks Twitch's certificate. Many
e-readers and Android devices have no certificate file it can use. If you see
"No CA certificate file found", download https://curl.se/ca/cacert.pem and put
it in the plugin folder.

## Limits
- Emotes, including 7TV, BTTV and FFZ, appear as their names, not pictures.
- No moderation tools, whispers or splits.
- Chat disconnects when you close the window or the device sleeps. Messages
  sent while disconnected are not fetched.
- Your auto-suspend setting still applies.
- Designed for touchscreens.
- Keeping Wi-Fi on and redrawing the screen uses noticeably more battery.
- Reading without an account relies on Twitch behaviour that is not documented
  and could change.

## License
Copyright (C) 2026 NightlyDegen. Released under the
[GNU Affero General Public License v3.0](LICENSE), the same license as KOReader.
It comes with no warranty.

Kindlerino is an unofficial project, not affiliated with or endorsed by Twitch,
Amazon, Chatterino or KOReader.
