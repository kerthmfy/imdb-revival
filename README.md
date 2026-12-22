# IMDb Revival

<img src="imdb-tweak/icon/icon-512.png" width="128" align="right" alt="IMDb Revival icon">

A tweak that brings the **IMDb 3.4.2** app back to life on **iOS 6**, on iPad and iPhone.

IMDb shut down the servers this old app talks to, so it opens to blank screens and errors.
IMDb Revival answers the app's requests from inside the app itself, using **TMDB** for titles
and people and **IMDb's own public endpoint** for ratings, Metascore and trailers, in the
formats the app expects.

## What works

- **Home screen**: top trailer banner, Now in Theaters, Coming Soon, and Recommended for you
- **Search** for movies, shows and people; falls back to TMDB if IMDb's suggestion host is down
- **Title pages**: banner, poster, rating, overview, cast & crew with photos, genres, release
  date, runtime, certificate, tagline, Storyline, Photos, You Might Also Like, User Reviews,
  Metascore, the **Watch Now** bar, and **Play Trailer**
  - Trailers play in the app's own player from IMDb's videos, on title pages and the home
    screen's top banner, on both iPhone and iPad.
- **TV series**: Episode Guide with a season picker; each episode opens its own page with
  cast, guest stars and stills
- **Actor pages**: banner, portrait, biography, birth details, Known For, photos, All Filmography
- **Genres**: top 50 films in each genre
- **Charts** (side bar section): Top 250, Bottom 100, Trending Movies, Trending Celebrities,
  Box Office (lifetime worldwide gross), Popular TV, Your History
- **Your account**:
  - **Sign in** with any email and password; it is local only and nothing is sent to IMDb
  - **Rate titles**: your rating shows on the title page and in Your Ratings
  - **Recommended for you** on the home screen, from titles you rated 7 or higher
  - **Watchlist**: add and remove titles; listed newest first
  - **Check In** from a title's share button: adds it to Your Check-Ins (already watched)
  - **Letterboxd**: imports star ratings and reviews from your public diary (latest ~50 entries)
    each time IMDb opens; nothing is sent to Letterboxd
  - **Simkl** or **Trakt**: ratings, watchlist and watched history sync both ways
- **Region**: certificates, release dates, where to watch, Coming Soon and In Theaters follow
  the country chosen in Settings
- **Speed**: posters and photos are cached on the device (20, 40 or 80 MB), and Coming Soon
  is looked up in the background

Tapping any poster or person opens its page, so you can browse from title to actor to title.

## What doesn't

- **Real IMDb accounts**: IMDb's account system for this app is dead, so sign-in is local only
  and nothing syncs with imdb.com.
- **Custom lists**: not saved yet.
- **Sharing ratings**: the "Share my rating" option is removed.
- **Trailers without an IMDb video**: no YouTube fallback yet.
- **News, trivia, quotes, goofs**: no free source, so these sections are hidden.
- **Dead iPhone menus**: Message boards, DVD & Blu-ray, Episode Recaps, On Tonight,
  Photo Galleries, Best Picture Winners and featured lists are removed.
- **Born Today and Birthdays**: TMDB cannot look people up by birthday, so they are removed.
- **Box Office weekend figures**: TMDB does not publish weekend grosses, so the chart shows
  lifetime worldwide gross instead.

## Requirements

- A jailbroken device on **iOS 6** (tested on an **iPad 2** and an **iPhone 4S**, both on iOS 6.1.3)
- The **IMDb 3.4.2** app (search archive.org or use Veteris to get it)
- Cydia packages: **Mobile Substrate**, **PreferenceLoader**, and **TLSFix** (`com.skyglow.tlsfix`)
- One free **TMDB** API key (v3 auth): <https://www.themoviedb.org/settings/api>

## Install

1. Add the Cydia source `https://kerthmfy.github.io/repo/`, then install **IMDb Revival**.
   Or download the `.deb` from the [releases](https://github.com/kerthmfy/imdb-revival/releases)
   and install it:
   ```sh
   dpkg -i dev.kerthmfy.imdbrevival_1.9.0_iphoneos-arm.deb
   ```
2. Open IMDb. The first launch asks for your TMDB key, checks it and saves it.
   **Later** leaves it for **Settings → IMDb Revival**.
3. If a page still looks empty, fully close IMDb and open it again.

## Settings

| Setting | What it does |
|---|---|
| TMDB key | title details, cast, photos, actor pages, charts and search fallback |
| Region | age ratings, release dates, where to watch and the home lists |
| Show where to watch | the Watch Now bar on title banners |
| Keep images on device | saves posters and photos; off deletes them |
| Image cache limit | 20, 40 or 80 MB; the oldest files are removed once passed |
| Username (Letterboxd) | imports ratings and reviews from your public diary |
| Service (Sync) | None, Simkl or Trakt |
| Simkl Client ID | optional: your own Simkl app's Client ID |
| Trakt Client ID, Client Secret, Redirect URI | your Trakt API app's details; secret and redirect are optional |
| Logging | writes requests to `Documents/imdb-probe.jsonl`; leave it off normally |
| Run check | tests TLSFix, the TMDB key, IMDb's ratings endpoint, the sync service, the route files and the image cache |

Changes take effect the next time IMDb is opened.

### Connecting Simkl

1. In Settings → IMDb Revival, set **Service** to **Simkl**.
2. Open IMDb. An alert shows a code; enter it at <https://simkl.com/pin>. The alert closes
   by itself and your library syncs.

It uses IMDb Revival's own Simkl Client ID, so no developer account is needed. To use your own
Simkl app instead, create one at <https://simkl.com/settings/developer> and paste its Client ID.

### Connecting Trakt

1. Create an API app at <https://app.trakt.tv/settings/apps/api/new>. The redirect URI
   `urn:ietf:wg:oauth:2.0:oob` works.
2. In Settings → IMDb Revival → Trakt, paste its **Client ID**. Secret and redirect URI are
   optional.
3. Set **Service** to **Trakt** and open IMDb. Enter the code shown at `auth.trakt.tv/activate`.

Ratings, the watchlist and watched history sync the same way as Simkl. Episode ratings stay
on the device. Trakt tokens refresh automatically.

### If something looks wrong

Open **Settings → IMDb Revival → Run check**. For a bug report, turn on **Logging**, reproduce
the problem, and attach `Documents/imdb-probe.jsonl` from the IMDb app's folder.

## How it works

The tweak loads into IMDb and intercepts its requests to the old IMDb hosts (`app.imdb.com`,
`api.imdbws.com`, `ios-app-config.media-imdb.com`, `ia.media-imdb.com`) with `NSURLProtocol`.

- **Page data** comes from TMDB, converted into the JSON shapes the app's model classes read.
- **Ratings, Metascore and trailer playback URLs** come from IMDb's public GraphQL endpoint
  and need no key. Trailers play in the app's own player; the signed URLs are renewed before
  their ~24 hour expiry.
- **Images** are relayed over HTTPS to Amazon/TMDB image servers, since the app only speaks
  HTTP to its old image host.
- **The app's layout file** is served with dead sections removed, banners enabled, and a Charts
  section added.
- **Caching** keeps answers on the device, so a page opened twice loads instantly.

On devices where Mobile Substrate cannot load tweaks into apps, the package also installs a
small background helper (`com.imdbrevival.watch`) that loads the tweak when IMDb starts.
Nothing in the IMDb app itself is modified; removing the package restores the app.

## Building from source

Needs [Theos](https://theos.dev) with the iOS 6.1 SDK and `ldid`.

```sh
cd imdb-tweak
make package FINALPACKAGE=1        # -> packages/dev.kerthmfy.imdbrevival_<version>_iphoneos-arm.deb
```

## Credits and legal

Movie and person data come from [TMDB](https://www.themoviedb.org). Ratings, Metascore and
trailer video come from IMDb's public GraphQL endpoint, used non-commercially on this hobby
project. Where-to-watch data comes from [JustWatch](https://www.justwatch.com). Sync is
provided by [Simkl](https://simkl.com) and [Trakt](https://trakt.tv) if you connect one.

This product uses the TMDB API but is not endorsed or certified by TMDB. Not affiliated with
or endorsed by IMDb or Amazon. No app binaries are included. IMDb, the IMDb app and its data
belong to IMDb.com, Inc.
