<img src="assets/icon.svg" width="64" height="64" alt="">

# Store for BookOrbit (KOReader plugin)

> Unofficial. Not made or endorsed by the BookOrbit project. BookOrbit's own plugin is at <https://bookorbit.app/koreader-plugin>.

Your [BookOrbit](https://bookorbit.app) library as a book store in KOReader, like the Kindle or
Kobo store. It opens from the Search or Tools menu, a gesture, or a tab in your launcher plugin:

- **Home**: a search box, then shelves of covers: *Recommended for you*, *New in the library* and
  *On your device*. Swipe a shelf for more, or tap *See all*.
- **Book page**: the cover, title, author and series, a big *Download* button (it becomes
  *Read now*), the description, and more books from the same series or author.
- **Requests**: search for a book that isn't in the library yet, see its cover and whether it was
  already requested, and request it as an ebook or audiobook. A library book without an
  audiobook offers *Request the audiobook*. *My requests* shows how far each one is.

A ✓ on a cover marks books already on the device. Covers download a few at a time in the
background and are cached, so pages open quickly the second time.

The store is a page in KOReader, not a separate app. Opened from the file browser, it takes the
place of the book list: the title row above it and a launcher's bars (ZenUI's tabs, for one) stay
on screen and keep working. Opened while reading, it uses the whole screen.

That's all it does. It syncs nothing: no reading progress, highlights or statistics, and it does
nothing while the store is closed. For syncing, use
[Sync for BookOrbit](https://github.com/beauxClash/bookorbitsync.koplugin) or BookOrbit's own
[KOReader plugin](https://bookorbit.app/koreader-plugin). They share the store's sign-in.

<img src="assets/screenshots/home.png" width="190" alt="Store home with shelves">
<img src="assets/screenshots/launcher.png" width="190" alt="The store inside the ZenUI launcher, with its tabs">
<img src="assets/screenshots/book.png" width="190" alt="A book page">
<img src="assets/screenshots/grid.png" width="190" alt="See all">
<img src="assets/screenshots/request.png" width="190" alt="Requesting a book">

## Install

Download `bookorbitstore.koplugin-<version>.zip` from
[Releases](https://github.com/beauxClash/bookorbitstore.koplugin/releases) and unzip it into
KOReader's `plugins` folder, so that you get a `bookorbitstore.koplugin` folder there. Restart
KOReader.

Or install it from a plugin manager:

- **ZenPM** (ZenUI): add this as a source, then install Store for BookOrbit from it:

  ```
  https://raw.githubusercontent.com/beauxClash/bookorbitstore.koplugin/main
  ```

- **App Store plugin**: search for it; the repository carries the `koreader-plugin` topic.

The store is under Search → **Store for BookOrbit** and Tools → **Store for BookOrbit**. It adds no
button of its own anywhere.

To reach it in one tap, put the **Store for BookOrbit** action on a gesture, or add it to your
launcher. In ZenUI: Zen Settings → Interface → Navbar → Tabs → Add → *Plugin Menu* (Store for
BookOrbit) or *Action* (Store for BookOrbit).

## Set up

Open the store and go to **Store settings**.

1. **Server and KOReader login**: your server address and the KOReader username and password
   from BookOrbit (Settings → KOReader). Skip this if Sync for BookOrbit or BookOrbit's own plugin
   is already signed in: the BookOrbit plugins share one login.
2. **Book requests** (optional): sign in once with your BookOrbit account. The store uses that
   sign-in to create an API key that can only make book requests, then signs out again. The
   password is not stored. You can also type in an API key you made yourself (read and write, with
   the *Book requests* permission). Your account needs the *Create API keys* permission.
3. **Download folder**: where books go. By default KOReader's download folder, or its home folder.

Books land in the folder layout BookOrbit uses for KOReader downloads.

## How it talks to BookOrbit

```
            KOReader login (x-auth-user / x-auth-key)
 store ───► /api/v1/koreader/plugin/catalog/…   browse, recommendations, download
   │
   └──────► /api/v1/book-requests, /metadata-fetch/stream
            API key (Authorization: Bearer bok_…)   search for new books, request, cancel
```

BookOrbit has two separate sign-ins and the KOReader one can't make requests, hence the API key.
The server and KOReader login are kept in KOReader's settings under `bookorbit` (shared with the
other BookOrbit plugins); the key, the download folder and the list of downloaded books in
`settings/bookorbit_store.lua` in KOReader's folder. Both are plain text, like KOReader's other
logins. Covers are cached in
`cache/bookorbit-store/` (at most 600 files). Covers of books you can request come straight from
the metadata provider (Open Library, Google Books, ...); no BookOrbit credentials go with them.
Signing out of the store forgets the login and the key (and so signs out the other BookOrbit
plugins too); revoke the key in BookOrbit under Settings → You → API keys.

## Test

```sh
test/run.sh
```

Needs Docker; CI runs it, plus `luacheck`, on every pull request. Starts a throwaway BookOrbit 3.10.0 with ten small test books (most with generated
covers), then

1. runs the HTTP client against it with KOReader's own LuaJIT and libraries
   (`test/client_test.lua`): sign-in, search, download, creating the API key, metadata search,
   requests, cancelling;
2. runs the whole plugin in KOReader's desktop emulator at a Kobo Clara's size, driven like a user
   by `test/emulator/bookorbitstoretest.koplugin`, and saves a screenshot of every screen to
   `test/emulator/out/`.

`KEEP=1 test/run.sh` leaves the server running at http://127.0.0.1:3999 (user `reader`,
password `Testpass123`).

## License

AGPL-3.0 ([LICENSE](LICENSE)), like KOReader and BookOrbit. See [CONTRIBUTING.md](CONTRIBUTING.md)
for how changes and releases work.
