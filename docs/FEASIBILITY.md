# What iOS allows

Researched in December 2026 for iOS 26 and 27. "Unproven" means no reliable source was found, so it needs a real phone.

| Wish | Answer |
|---|---|
| Start by itself when the drive is plugged in | **No.** iOS has no such trigger for apps. Minimum is opening the app and one tap. The Action button can open it and start the backup. |
| Choose the drive only once | **Unproven.** An Apple engineer says saved access to external drives [often breaks after unplugging](https://developer.apple.com/forums/thread/797469). The app tries, and otherwise asks again. The backup itself is always recognised. |
| Keep going while using other apps | **Yes in principle** (iOS 26 and later), using [continued processing tasks](https://developer.apple.com/documentation/backgroundtasks/bgcontinuedprocessingtask). iOS may end them at any time. Writing to a USB drive this way is unproven. |
| Lock the phone and leave it overnight | **Do not count on it.** Apple has [acknowledged a bug](https://developer.apple.com/forums/thread/796138) that stops the work when a locked phone sleeps, and no fix was confirmed. Use **Dim Screen** and leave the app open. |
| Remove thousands of photos with one tap | **One confirmation per request.** Reports of failures begin at about 10,000 photos, so the app asks once per 2,000. |
| Empty Recently Deleted | **No.** [No app can](https://developer.apple.com/documentation/photos/phphotolibrary). The user must do it in Photos, or wait about 30 days for the space. |
| Quick removal of 200 GB | **Unmeasured.** No trustworthy timings were found. Going year by year limits the risk. |
| Know the size in advance | **iOS 27: yes. iOS 26: estimated.** |
| Copy photos kept only in iCloud | **No**, because the app never goes online. They are counted, reported and never removed. |

## Good to know

- **iCloud Photos:** if it is on, removing a photo removes it from all devices. If iCloud storage is over its limit, removal can be immediate and permanent.
- **Shared Library:** apps cannot tell shared photos apart, and removing one removes it for everyone.
- **RAW photos** are backed up but not removed by the app, because of [an iOS bug](https://developer.apple.com/forums/thread/806349) that can hang all later removals.
- **Hidden album:** iOS does not show its photos to apps while it is locked, which is the default.
- **Speed:** Pro models have fast USB. Others are limited to USB 2, so 200 GB takes roughly three hours including the check (an estimate).
- **Drives:** use exFAT if the drive should also work on a PC. FAT32 cannot hold files over 4 GB, and NTFS cannot be written by iPhone. An SSD is safer than a spinning disk, which may need more power than the phone gives.
