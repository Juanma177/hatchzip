# HatchZip for iOS (unofficial port, for sideloading)

A SwiftUI front end over HatchZip's own Rust engine (`crates/core`), called through a small C interface in `crates/ios`. It extracts ZIP, 7z, tar, `.tar.gz`, `.tar.bz2`, `.tar.xz`, `.tar.zst` and RAR archives, including split volume sets, in place, the same way the desktop app does: the archive shrinks as the files come out, so the iPhone only needs free space for the extracted files.

The app uses no entitlements (no iCloud, no App Groups), so a free Apple ID can sign it.

## 1. Build the IPA (no Mac needed)

The build runs on a GitHub Actions macOS runner.

1. Create your own GitHub repository from this folder: fork `xevrion/hatchzip` on GitHub, or create a new empty repository. Push this folder's `main` branch to it.
2. On the repository's **Actions** tab, enable workflows if GitHub asks.
3. The **iOS** workflow runs on every push to `main`. You can also start it by hand: **Actions**, then **iOS**, then **Run workflow**.
4. When it finishes (about 10 to 20 minutes the first time), download `HatchZip.ipa` from the **ios-latest** release on the repository's main page. It is also attached to the run as the `HatchZip-ipa` artifact, as a zip that contains the `.ipa`.

macOS runners are free on public repositories. Private repositories get a monthly allowance, and macOS minutes use it up 10 times faster.

On a Mac with Xcode, Rust and XcodeGen (`brew install xcodegen`) installed, `sh ios/build.sh` builds the same file into `ios/build/HatchZip.ipa`.

## 2. Install it with a free Apple ID (Sideloadly, Windows)

1. Install **iTunes** and **iCloud** from Apple's website, not the Microsoft Store versions. Sideloadly needs their drivers.
2. Install **Sideloadly** from sideloadly.io.
3. Connect the iPhone with a USB cable, unlock it, and tap **Trust** on the phone.
4. Open Sideloadly, drag `HatchZip.ipa` onto it, enter your Apple ID, and click **Start**. Use a secondary Apple ID if you prefer not to use your main one.
5. On the iPhone, turn on Developer Mode: **Settings**, **Privacy & Security**, **Developer Mode**. The phone restarts.
6. Trust your certificate: **Settings**, **General**, **VPN & Device Management**, tap your Apple ID, then **Trust**.

AltStore (altstore.io) works too. Install AltServer on the PC, then open the `.ipa` from AltStore on the phone.

### Free account limits

- The app stops opening after **7 days**. Sign it again with Sideloadly. Its auto-refresh option can do this while the phone and the PC are on the same Wi-Fi.
- At most 3 sideloaded apps can be installed at once with a free Apple ID.
- Signing it again normally keeps the app's files. Still, finish any extraction before you sign it again: a half-done extraction records full file paths, and iOS can move the app's folder when it is reinstalled.

### Or run it inside LiveContainer

LiveContainer runs an `.ipa` without installing it, so it does not use up one of the 3 app slots or need its own weekly re-sign. HatchZip needs no entitlements, and LiveContainer redirects its home and Documents folders, so the engine works there unchanged. Tap **+** in LiveContainer and choose `HatchZip.ipa`.

In HatchZip's app settings in LiveContainer:

- Leave **(Legacy) Fix File Picker** off. It makes every file picker copy what you pick into the app's Inbox. Picking a folder would then copy the whole folder, and picking an archive would copy it, which defeats extracting in place and can fill the phone.
- If **Add a folder…** or **Move archives into HatchZip…** does nothing when you tap **Open**, turn on **Fix File Picker** (the one without "Legacy"). It does not copy anything.

Differences from a normal install:

- There is no **On My iPhone**, **HatchZip** folder. HatchZip's own folder is inside LiveContainer's data, under **On My iPhone**, **LiveContainer**, **Data**, **Application**. **Show in Files** in the app opens it. It is usually simpler to use **Add a folder…** and extract archives where they already are, such as **Downloads**.
- HatchZip does not appear in the share sheet or under **Open in**, since LiveContainer registers no file types for the apps it runs. Share the archive to **LiveContainer** instead and pick HatchZip, or use **+** in the app.
- Launch HatchZip normally, not in a multitask window. Multitask windows run apps in an app extension process, which iOS gives less memory. Large 7z archives may need a lot of memory to decode.
- Finish any extraction before you move HatchZip to another data container in LiveContainer. A half-done extraction records full file paths.

## 3. Using it

- In the **Files** app, put archives in **On My iPhone**, **HatchZip**. The app lists everything in that folder. You can also tap **+**, then **Move archives into HatchZip…**. A move on the same storage takes no extra space.
- To extract where an archive already is, such as **On My iPhone**, **Downloads**, tap **+**, then **Add a folder…**, and pick that folder. HatchZip remembers it.
- Tap an archive to see whether it fits, then tap **Extract**. The extracted files go into a folder named after the archive, next to it. **Keep archive** does a normal extraction that leaves the archive unchanged.
- Keep the app open while it extracts. iOS suspends apps in the background, so leaving the app pauses the extraction. Progress is saved, and **Resume** continues from where it stopped, even after the app was closed or crashed.
- Use folders on the iPhone itself. iCloud Drive and other cloud folders may not have the whole archive downloaded and may not allow a file to be shortened in place.

## Layout

| Path | What it is |
|---|---|
| `crates/ios` | Rust static library: `hz_inspect`, `hz_extract`, `hz_progress`, `hz_stop` (`include/hatchzip.h`), each returning JSON |
| `ios/HatchZip` | SwiftUI app |
| `ios/project.yml` | XcodeGen spec for the Xcode project |
| `ios/build.sh` | Builds the Rust library and an unsigned `.ipa` |
| `.github/workflows/ios.yml` | Runs `build.sh` on a macOS runner and publishes the `.ipa` |

The engine needed only a few `cfg` lines for iOS: `crates/core/src/platform` uses its macOS code on iOS too (same kernel, same APFS), and `chosen.rs` and `fsutil.rs` treat iOS as macOS.
