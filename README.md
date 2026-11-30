# IMDb Revival

<img src="imdb-tweak/icon/icon-512.png" width="128" align="right" alt="IMDb Revival icon">

A tweak that brings the **IMDb 3.4.2** app back to life on **iOS 6**.

IMDb shut down the servers this old app talks to, today it opens to blank screens and
errors. IMDb Revival answers the app's requests from inside the app itself, using
**TMDB** and **OMDb's** databases, in the exact formats the app expects.

## What works

- **Home screen**: hero carousel, Coming Soon, Now in Theaters, and Recommended for you
- **Search** for movies, shows and people
- **Title pages**:
  - banner, poster, rating, overview, director, writers and full cast with photos;
  - genres, release date, runtime, certificate, tagline, Storyline;
  - a Photos row, and full-screen photos;
  - You Might Also Like;
  - User Reviews from TMDB, and the Metascore from OMDb;
  - your region's age rating (MTRCB in the Philippines) and release date;
  - a **Watch Now** bar on the banner naming the services the title streams on in your
    region (can be switched off).
- **TV series**: the Episode Guide with a season picker. Each episode opens its own page with
  its cast, guest stars and stills.
- **Actor pages**: banner, portrait, biography, birth details, Known For, photos, All Filmography
- **Genres**: tap a genre for the top 50 films in it
- **Charts** (new side bar section):
  - Top 250 and Bottom 100;
  - Trending Movies and Trending Celebrities;
  - Box Office and Popular TV;
  - Your History.
- **Your account**:
  - **Sign in** with any email and password. The account is local to the app: nothing is sent
    anywhere.
  - **Rate titles**. Your rating shows on the title page and in **Your Ratings**. Ratings are
    stored on the device, and sent to Simkl if you connect it.
  - **Recommended for you** on the home screen, built from the titles you rated 7 or higher.
  - **Letterboxd**: enter your Letterboxd username in Settings and the star ratings and reviews
    from your public diary (the latest ~50 entries) are imported each time IMDb opens.
    ★★★★½ becomes 9/10, and your review shows first under User Reviews. Nothing is sent to
    Letterboxd.
  - **Watchlist**: add and remove titles; the Watchlist screen lists them newest first.
  - **Check In** (a title's share button > Check In > Just Check In) adds the film or episode to
    **Your Check-Ins**.
  - **Simkl**: ratings, the watchlist and what you watched sync both ways. Ratings you make or remove in IMDb
    are sent to Simkl, and your Simkl ratings for films and shows come into Your Ratings each
    time IMDb opens. The watchlist mirrors Simkl's Plan to Watch. Your Check-Ins shows your
    Simkl watch history (the latest 100 films and series, with each series' latest episode), and
    checking in marks the film or episode watched on Simkl. A series page's Check In marks
    nothing, and a film you have already watched counts again only with Simkl's rewatch feature
    (PRO/VIP). Episode ratings stay on the device. See [Connecting Simkl](#connecting-simkl).
- **Region**: certificates, release dates, where to watch, Coming Soon and In Theaters follow
  the country chosen in Settings (about 40 countries, or Automatic).
- **Speed**: posters and photos you have seen are kept on the device (up to 40 MB), and
  Coming Soon titles are looked up in the background so they open instantly.

Tapping any poster or person opens its page, so you can browse from title to actor to title.

## What doesn't

- **Real IMDb accounts**: IMDb's account system for this app is gone, so sign-in is local
  only and nothing syncs with imdb.com.
- **Custom lists**: these are not saved yet.
- **Sharing ratings**: the "Share my rating" option is removed.
- **Metacritic critic reviews**: only the Metascore is shown, without critic counts or links.
- **Trailers**: the old video host no longer serves them.
- **Showtimes**: there is no free source, so the menu entries are removed.
- **News, trivia, quotes, goofs**: there is no free source, so these sections stay hidden.
- **Message boards, DVD & Blu-ray, Episode Recaps, On Tonight, Photo Galleries, Best Picture
  Winners, featured lists**: their sources are gone, so the iPhone menus no longer list them.
- **Born Today and Birthdays**: TMDB cannot look people up by birthday, so these are removed.
- **Box Office dollar figures**: TMDB does not publish weekend grosses, so only the films are shown.
- **First launch**: the home page's top rows start empty and fill in by themselves once the
  live lists have loaded (up to about a minute the first time).

## Requirements

- A jailbroken device on **iOS 6**. Tested on an **iPad** and an **iPhone 4S**, both on
  iOS 6.1.3.
- The **IMDb 3.4.2** app, you can search one up or use veteris.
- These packages from Cydia:
  - **Mobile Substrate**;
  - **PreferenceLoader**;
  - **TLSFix** (`com.skyglow.tlsfix`), which lets iOS 6 talk to modern secure servers.
- Two free API keys:
  - **OMDb**: <https://www.omdbapi.com/apikey.aspx>
  - **TMDB**: <https://www.themoviedb.org/settings/api>

## Install

1. Build the package (see below), or use a release `.deb` if one is published.
2. Copy it to the device and install it:
   ```sh
   dpkg -i com.kerth.imdbrevival_1.8.1_iphoneos-arm.deb
   ```
3. Open **Settings → IMDb Revival** and enter your OMDb and TMDB keys.
4. Close IMDb completely (double-press Home, swipe it away), then open it again.

## Settings

| Setting | What it does |
|---|---|
| OMDb key | ratings, Metascore, plot, genres, runtime, certificate, release date, director, writers |
| TMDB key | cast, photos, banners, actor pages, filmography, user reviews, recommendations, charts |
| Region | the country for age ratings, release dates, where to watch and the home lists |
| Show where to watch | the Watch Now bar on title banners |
| Keep images on device | saves posters and photos (up to 40 MB); off deletes them |
| Letterboxd username | imports the star ratings from your public Letterboxd diary |
| Sync service | None or Simkl. None disconnects Simkl and removes its ratings and watchlist titles from the device. |
| Simkl Client ID | optional: your own Simkl app's Client ID instead of IMDb Revival's (see below) |
| Logging | writes every request to the app's `Documents/imdb-probe.jsonl` for debugging. Leave it off: the file grows without limit. |

Changes take effect the next time IMDb is opened.

The key fields accept paste, which is easier than typing a 32-character key on the device.
Text or email the key to yourself, or open the key page in the device's Safari, then copy it.
On a jailbroken device with OpenSSH you can also set both keys from a computer:

```sh
ssh root@<device-ip> 'cat > /Library/IMDbRevival/keys.plist' <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>OMDbAPIKey</key><string>your-omdb-key</string>
  <key>TMDBAPIKey</key><string>your-tmdb-key</string>
</dict></plist>
PLIST
```

Keys typed in Settings win over this file.

### Connecting Simkl

1. In Settings > IMDb Revival, set Sync service to Simkl.
2. Open IMDb. An alert shows a code. Enter it at [simkl.com/pin](https://simkl.com/pin) on
   any device, and the alert closes by itself.

You sign in to your own Simkl account; the tweak only ever sees your data. It uses IMDb
Revival's own Simkl Client ID, so no developer account is needed. To use your own Simkl app
instead, create one at [simkl.com/settings/developer](https://simkl.com/settings/developer)
(a TV, device or mobile app, not a server app) and paste its Client ID in Settings.

The first sync brings in your whole library (ratings, watchlist and watch history) within a
minute of opening IMDb, with Simkl's posters. Changes and removals apply right away. Removing a title from the watchlist in IMDb removes it from Simkl only while it is still
in Plan to Watch there, so a title you have since watched or rated keeps its history.

## How it works

The tweak loads into the IMDb app and intercepts its network requests (`NSURLProtocol`) to
IMDb's old hosts: `app.imdb.com`, `api.imdbws.com`, `ios-app-config.media-imdb.com` and
`ia.media-imdb.com`. For each request it builds the response the app would have received in
2013:

- **Page data** comes from TMDB and OMDb, converted into the JSON shapes the app's own model
  classes read. Those shapes were recovered from the app binary.
- **Images** are fetched from TMDB or Amazon's image servers over HTTPS and handed to the app,
  which only speaks plain HTTP to its old image host.
- **The app's layout file** is served with a few edits:
  - dead sections are removed;
  - the banners are switched on;
  - a Charts section is added to the side bar.
- **IDs**: TMDB titles and people get IDs the app accepts, and these are converted to real
  IMDb IDs only when a page is opened. Browsing never waits on extra lookups.
- **Caching**: answers are cached on the device, so a page opened twice loads instantly.

On devices where Mobile Substrate cannot load tweaks into apps, the package also installs a
small background helper (`com.imdbrevival.watch`). It loads the tweak each time IMDb starts.

Nothing in the IMDb app itself is modified. Removing the package returns the app to its
original state.

## Building from source

Needs [Theos](https://theos.dev) with the iOS 6.1 SDK, plus `ldid`.

```sh
cd imdb-tweak
make package FINALPACKAGE=1        # -> packages/com.kerth.imdbrevival_<version>_iphoneos-arm.deb
```

The icon is drawn by `imdb-tweak/icon/make_icon.py` (needs Pillow).

## Troubleshooting

- **Blank pages or "error"**:
  - check that both keys are set in Settings and that TLSFix is installed;
  - then fully close and reopen IMDb.
- **Something stopped working after reopening the app**: make sure the package is installed.
  On devices without working Substrate, the background helper must be running
  (`launchctl list | grep imdbrevival`).
- **Reporting a bug**: turn on Logging, reproduce the problem, and attach
  `Documents/imdb-probe.jsonl` from the IMDb app's folder.

## Credits and legal

Movie and person data come from [TMDB](https://www.themoviedb.org) and
[OMDb](https://www.omdbapi.com). This product uses the TMDB API but is not endorsed or certified
by TMDB. Where-to-watch data is provided by [JustWatch](https://www.justwatch.com).

Not affiliated with or endorsed by IMDb or Amazon. No app binaries are included. IMDb, the IMDb
app and its data belong to IMDb.com, Inc. This is a hobby project to keep an app you already own
working on old hardware.
