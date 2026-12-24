# Books

[← Back to the README](../README.md)

[Calibre-Web-Automated](https://github.com/crocodilestick/Calibre-Web-Automated) holds the ebook
library. Anything dropped into its ingest folder (an SMB path on the `data` share) is imported,
converted to EPUB and removed from the folder within seconds. The library lives in `appdata`, not
on the array: `appdata` is cache-only, so the mover never touches Calibre's `metadata.db`, and the
weekly appdata archive backs it up.

**`book-requests/`** is a small Discord bot (discord.py, built locally on the server) that turns
that into a request queue for a shared Kindle:

| Who | Sees | |
|---|---|---|
| Family | `/book title:<search>` | Open Library autocomplete; a DM card tracks the request, and a final DM says it's on the Kindle |
| Admin | Approve / Decline cards in DMs; `/books list \| send \| kindle \| link` | `/books` is hidden from non-administrators and checked again in the bot |

The bot polls the library's `metadata.db` (read-only). Each new book is announced in `#books`. When
it fuzzy-matches an open request (title without subtitle or series, author surname), the bot marks the
request fulfilled and emails the EPUB to the Kindle's Send-to-Kindle address over SMTP. Amazon no longer
takes MOBI or AZW3 by email, so it sends EPUB or PDF. Failed sends, files that sit in ingest for 30 minutes,
and requests approved a week ago with nothing arrived all go to `#warnings`. Each poll pings
healthchecks.io.

Config is environment variables only (token, channel and role IDs, SMTP app password, Kindle address);
see the top of `bot.py`. On the server they live in an env file next to the bot's state (chmod 600).
