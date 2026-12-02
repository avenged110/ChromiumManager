# Chromium Manager

An unpolished macOS 15 application for backing up and restoring Chromium profiles and configuration details.

- Generate a file package containing any mix of user-set flags, custom search engines, all other settings, bookmarks, cookies, open tabs and windows, and unpacked extensions.
- Use this file package to restore those items which were backed up, putting your Chromium installation right back as it was.
- Backups are per-profile and automatically verified after writing. Chromium must be quit before a backup or restore can take place.
- If corrupted data is found in a backup or the application's content at the time of backup, recovery may optionally proceed on a best-effort basis.

Since Google inexplicably fails to offer a simple way to export user profiles (and all ancillary data) for local backup and since I was sick of having to manually configure new Chromium installations, Chromium Manager makes it dead-simple to backup and carry over your existing data.

![Chromium Manager's main window showing the options available.](README_hero_image.png)

## Installation

Chromium Manager is not signed with an Apple Developer ID and is not notarized. To launch it, you can either disable Gatekeeper, remove the quarantine flag manually with the command below (using the appropriate path for your installation, of course), navigate to System Settings > Privacy & Security and click "Open Anyway" after first attempting a launch, or build it yourself with Xcode (open `Chromium Manager.xcodeproj` in Xcode and choose Product > Build).

```sh
xattr -dr com.apple.quarantine "/Applications/Chromium Manager.app"
```

## System Requirements and Security

- macOS 15.6.0 or later, Apple Silicon only.
- Uses Apple's Hardened Runtime and is compliant with Swift 6 (Strict Concurrency and Strict Memory Safety); built against Xcode 26.3.
- The application will request you authenticate with your login keychain when backing up in order to access your Chromium data.
- Chromium Manager can optionally backup a profile's cookies, so the subsequent backup package should be handled securely when doing so.

## Support

If you find a bug, please report it here on GitHub and I will try to fix it. If it affects macOS 15, I will try harder. Please be as thorough in your reporting as you can.

You're welcome to request features or changes if you're so-inclined, and I will give such requests due consideration, but just know that this application was built first and foremost for an audience of one and I consider it largely feature-complete at this time.

Chromium Manager is available in English only, by design.

## Note

I am not a software engineer; all of the code for this project was written by Anthropic's Claude models. That said, I use all of the applications under this account regularly in my daily life, so while they're not perfect, I'm confident in their efficacy and general reliability.

## License

Chromium Manager is free software, licensed under the GNU General Public License, version 3 only (GPL-3.0-only). Copyright © 2026 avenged110. The full license text is in `COPYING`.
