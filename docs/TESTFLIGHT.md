# Getting builds onto your iPhone

You need a paid Apple Developer Program membership, with any pending agreements accepted by the Account Holder.

GitHub builds the app on its own Macs, signs it and sends it to TestFlight. Set this up once, in the browser. **Never put the key in the code, an issue or a chat.**

## 1. Register the app with Apple

1. Open [Identifiers](https://developer.apple.com/account/resources/identifiers/list), tap **+**, then **App IDs** > **App**.
2. Enter a description and an explicit **Bundle ID**, such as `se.yourname.photobackup`. It can never be changed after the first upload, and users do not see it. No capabilities are needed.
3. Open [App Store Connect](https://appstoreconnect.apple.com/apps), tap **+** > **New App**. Choose iOS and that bundle ID. The name can be changed later but must be unique on the App Store. SKU can be anything.

## 2. Create a key

1. In App Store Connect, open **Users and Access** > **Integrations** > **App Store Connect API** > **Team Keys**.
2. The first time, the Account Holder must tap **Request Access** and accept the terms. Apple may take a while to approve it.
3. Tap **Generate API Key**, or **+** if you already have one. Set access to **Admin**. Developers report that lower levels cannot sign apps this way.
4. Note the **Key ID** and the **Issuer ID**, and download the `.p8` file. It can only be downloaded once.
5. Find your **Team ID** under [Membership details](https://developer.apple.com/account#MembershipDetailsCard).

## 3. Give them to GitHub

1. In this repository, open **Settings** > **Environments** > **New environment** and name it exactly `testflight`.
2. Under **Deployment branches and tags**, choose **Selected branches and tags** and add `main`. This keeps the key away from every other branch.
3. In the same place, add these:

| Kind | Name | Value |
|---|---|---|
| Secret | `ASC_KEY_P8` | The whole text of the `.p8` file, including the BEGIN and END lines |
| Secret | `ASC_KEY_ID` | Key ID |
| Secret | `ASC_ISSUER_ID` | Issuer ID |
| Variable | `APPLE_TEAM_ID` | Team ID |
| Variable | `BUNDLE_ID` | The bundle ID from step 1 |

On an iPhone, the `.p8` file may not open. In Files, open the folder's **…** menu > **View Options** > **Show All Extensions**, rename the file to end in `.txt`, open it and copy the text. Afterwards delete it, then also delete it under **Browse** > **Recently Deleted**.

## 4. Build and install

1. In this repository, open **Actions** > **TestFlight** > **Run workflow**.
2. The first time, it makes an internal testing group and invites the account holder by email. You can add others in App Store Connect, under the app's **TestFlight** tab.
3. Install Apple's TestFlight app on the iPhone and accept the invitation. Each build works for 90 days.

The run also makes one distribution certificate and one profile, both named "App build", in your Apple account, and uses them again every time. Leave them there. [Tools/testflight.py](../Tools/testflight.py) explains why.

If a run is cancelled after about 15 minutes with "not acquired by Runner", GitHub had no free Mac. Nothing is wrong with the app: tap **Re-run jobs**.

If an error mentions a missing or expired agreement, the Account Holder must accept it with Apple first.

If the key ever leaks, revoke it at once under **Team Keys**.
