# UploadHub

A small Mac app (SwiftUI) that uploads many videos to YouTube, even over a slow connection. The upload runs in the app, not in the browser. If the connection drops, it continues where it left off, even after restarting the Mac. Every video arrives as a private draft with its title taken from the file name and a description from a template. Private videos already on the channel, such as drafts from YouTube Studio, can be brought in line with the same template. Runs entirely locally and talks only to Google.

![UploadHub with sample videos](docs/screenshot.png)

> [!NOTE]
> The screenshot shows sample data only. The app's interface is in German and always dark (a Darcula look); labels are quoted below with their English meaning.

**Contents:** [Installation](#installation) · [Google Cloud setup](#google-cloud-setup-once) · [Usage](#usage) · [Data](#data) · [Building](#building) · [Known limitations](#known-limitations) · [Feedback](#feedback)

## Installation

**Requirements:** macOS 14 or later and the Command Line Tools (`xcode-select --install`).

There is no download to install: you build the app from source, which takes about a minute.

```bash
git clone https://github.com/marionitschke/uploadhub.git
cd uploadhub
./build.sh --install
```

The app is then in `/Applications/StudioHub/UploadHub.app`. Because it is built on your Mac and signed ad hoc, it starts without a Gatekeeper prompt.

- **Update:** `git pull`, then `./build.sh --install` (not while UploadHub is running)
- **Uninstall:** `rm -rf /Applications/StudioHub/UploadHub.app ~/Library/Application\ Support/UploadHub ~/Library/Logs/UploadHub.log`, then delete the keychain item „UploadHub“ in Keychain Access (your videos stay where they are)

## Google Cloud setup (once)

YouTube only accepts uploads from apps that have their own access to the YouTube Data API. You create that access once in your own Google Cloud project; nothing goes through a third party.

1. [Google Cloud Console](https://console.cloud.google.com/): create or pick a project and enable **YouTube Data API v3** under APIs & Services → Library.
2. **Google Auth Platform**: app name e.g. UploadHub, audience **External**, publishing status **Testing**. Add your Google account under **Audience → Test users**. A channel in a brand account is a Google account of its own and needs its own entry: its address ends in `@pages.plusgoogle.com` and is shown at [myaccount.google.com/brandaccounts](https://myaccount.google.com/brandaccounts) → the brand account → **Kontoprofil aufrufen** (view account profile). Google may take a few minutes before a new test user can sign in.
3. **Clients → Create client → Desktop app**, then download the JSON file.
4. In UploadHub, **Google-Konto** (Google account) → **Client-Datei wählen …** (choose client file) → that JSON. The app copies it to its own folder (readable only by you), so the download can be deleted afterwards.

> [!IMPORTANT]
> The client file contains your project's client secret. Never commit it; this repository's `.gitignore` already excludes `client_secret_*.json`.

The same steps are in the app under **So wird das Cloud-Projekt eingerichtet** (how to set up the Cloud project).

## Usage

In the sidebar (⌘1 to ⌘4):

- **Google-Konto** (Google account): **Mit Google anmelden** (sign in with Google) opens the sign-in in your normal browser. Google warns that the app has not been verified (it is your own app in testing mode): click the **Weiter** (continue) link, not the blue **Zurück** (back) button, which cancels the sign-in; then tick all permissions. Uploading needs „YouTube-Videos verwalten“ (manage your YouTube videos) and „YouTube-Konto abrufen“ (view your YouTube account); „YouTube-Konto verwalten“ (manage your YouTube account) is only needed for **Kanal-Videos**. A channel signed in without it is listed with „nur Hochladen“ (upload only); **Neu anmelden** (sign in again) adds it, and running uploads go on. Safari may then warn „Diese Verbindung ist nicht sicher“ (this connection is not secure) for `http://127.0.0.1:…`: click **Fortfahren** (continue). That address is your own Mac, where UploadHub receives the sign-in.
  - **Several channels:** a Google account with several YouTube channels (brand accounts) needs one sign-in per channel. Click **Weiteren Kanal anmelden** (sign in another channel) and pick the other channel in Google's channel chooser. Each channel is listed with its name; the one marked **Ziel für Uploads** (upload target) receives new uploads.
  - The daily counter **Heute begonnen** (started today) shows how many uploads were started on the current YouTube day.
- **Vorlage** (template): the title is the file name without extension, optionally with underscores as spaces. **Aus dem Titel entfernen** (remove from title) takes texts out of every title, comma-separated and ignoring case, e.g. a source tag like `+kamera video+`; a dash left over at the start or end goes with it. Two rules for concert recordings named band, date, venue (both on by default, each can be switched off):
  - **Datum ausschreiben** (write out the date): the first date, day–month–year, becomes `dd.MM.yyyy`, whether written `02 04 05`, `02.04.05`, `17 10 2004` or `1.5.04`. A two-digit year up to the current one means 20xx, a later one 19xx. Invalid dates (`31 02 05`) are left alone.
  - **Bandname in Großbuchstaben** (band name in capitals): everything before that date in capitals. `Abendrot_12_03_05_Stadthalle +kamera video+.mp4` → „ABENDROT 12.03.2005 Stadthalle“. An „am“ right before the date stays lowercase („STURMGLAS am 03.05.2004 …“), a standalone dash ends the name, and without a date a year marks the end („ROST 1999 Stadthalle …“). Titles with neither stay as they are.

  The description is a template with placeholders `{titel}` (title), `{dateiname}` (file name with extension) and `{jahr}` (current year), e.g. a copyright notice. Also for all videos: visibility (default **Privat (Entwurf)**, private draft), category, language, made for kids, tags, and whether subscribers are notified (off by default). Changes apply to every video whose upload has not started yet.
- **Videos:** add files or folders with **Videos hinzufügen …** (⌘O) or drag and drop (folders: top level only, sorted by name, duplicates skipped). Choose the channel under **Hochladen auf** (upload to) above the list, then **Alle hochladen** (upload all, ⇧⌘U).
  - Uploads run one after another in the order of the list. Each video keeps the channel it was started for; a single video can be moved to another channel via its context menu before it starts.
  - The pencil edits title and description of a single video. Titles YouTube would reject (empty, over 100 characters, `<` or `>`) are marked and skipped.
  - On connection errors, UploadHub retries after 10 s, 30 s, 1 min and then every 2 min. Without internet, it waits until the connection is back. Resuming asks YouTube how many bytes have arrived and sends only the rest, so a video is never uploaded twice.
  - If YouTube no longer knows the upload session (it keeps it for about a week), the video starts over. If that happens three times in a row without any bytes arriving, the video stops with an error instead of using up quota; the retry button starts it again.
  - **Daily limit:** YouTube allows about 100 uploads per project and day. When YouTube says the limit is reached, the queue pauses and continues automatically after the reset at midnight Pacific time (9:00 in Germany). **Jetzt versuchen** (try now) tries earlier.
  - If a channel's sign-in expires, its videos show „Anmeldung nötig“ (sign-in required). Sign in again under Google-Konto; the videos continue on their own.
  - **Ruhezustand verhindern** (prevent sleep) keeps the Mac awake while uploading. A closed laptop on battery still goes to sleep.
  - Quitting interrupts a running upload; it resumes on the next launch. If the file was changed in the meantime, the video stops with an error instead of mixing two versions.
  - Finished videos link to YouTube Studio, where you publish the drafts.
- **Kanal-Videos** (channel videos): pick a channel and click **Private Videos laden** (load private videos). UploadHub lists the channel's private videos, drafts from YouTube Studio included, and shows for each the title and description the template would give it: the current title with the template's title rules (underscores, „Aus dem Titel entfernen“, date, band name), and the description from the template (`{dateiname}` is the uploaded file's name if YouTube reports it, otherwise the title). Videos that already match are only counted; public and unlisted videos are left out.
  - Nothing changes until **Ändern** (change) and a confirmation, and only the ticked videos. Only title and description change; tags, category, language and visibility are sent back as they were, so a draft stays a draft.
  - Before each run, the old titles and descriptions go to a backup file (**Sicherungen …**, backups). Changes on YouTube can only be undone by hand.
  - Each change costs 50 of the API's 10,000 daily units, so just under 200 videos per day; the upload quota is separate. When the units are used up, the run stops and **Ändern** continues with the rest after the reset (9:00 in Germany). A missing permission, sign-in or connection also stops the run; a single video YouTube refuses is marked and the next one goes on.

**Uploads** menu: the four panes (⌘1 to ⌘4), upload all (⇧⌘U), resume all (⇧⌘R), pause all (⇧⌘.).

## Data

- List, settings and channels: `~/Library/Application Support/UploadHub/state.json`. If it can't be read, it is kept as `state-defekt-<time>.json` next to it (the log says so) instead of being overwritten.
- Client file: `~/Library/Application Support/UploadHub/google-client.json`
- Sign-in: the refresh tokens of all channels are in one keychain item „UploadHub“. After rebuilding the app, macOS asks once whether UploadHub may read it again (**Immer erlauben**, always allow).
- Backups of titles and descriptions before changes under Kanal-Videos: `~/Library/Application Support/UploadHub/Sicherungen/Kanal-Videos <time>.json`
- Log: `~/Library/Logs/UploadHub.log` (also shown at the bottom of Videos and Kanal-Videos)
- The videos themselves are only read, never moved or changed.

## Building

Only the Command Line Tools are needed, no Xcode:

```bash
./build.sh            # build/UploadHub.app
./build.sh --install  # also copies it to /Applications/StudioHub (not while it is running)
./build.sh --icon     # redraws the app icon
Tests/run.sh          # tests sign-in, uploads, resuming, limits, both channels and Kanal-Videos against a local mock of Google
scripts/snapshot.sh   # snapshot variant: window images in build/snapshot/, changes nothing
```

The tests never contact Google and never touch the keychain: each scenario runs in `build/test/<name>` against `Tests/youtube_mock.py`.

## Known limitations

- In publishing status **Testing**, Google lets a sign-in expire after 7 days. UploadHub then asks for a new sign-in and continues afterwards. Publishing the app (Auth Platform → Audience → Publish app, without verification) removes that limit; the warning about the unverified app stays.
- Videos are uploaded as private (or unlisted/public, if chosen). YouTube has no real "draft" status in the API; publishing happens in YouTube Studio.
- Thumbnails, playlists, chapters and subtitles are not set by UploadHub.
- The API has no draft flag, so **Kanal-Videos** lists all private videos; untick the ones that should stay as they are.
- The daily limit of about 100 uploads is counted by YouTube per Cloud project, not per channel.

## Feedback

Bugs and suggestions are welcome as [issues](https://github.com/marionitschke/uploadhub/issues). For a bug, the relevant lines from `~/Library/Logs/UploadHub.log` help; the log never contains tokens or the client secret.
