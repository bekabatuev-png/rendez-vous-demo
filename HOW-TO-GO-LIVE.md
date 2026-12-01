# Rendez-vous: how to make it live

The app has two modes:
- **Demo**: `config.js` is empty. Nothing is saved.
- **Real**: `config.js` has your Supabase keys. Real accounts, friends, chats, calls and stories, shared between everyone.

## 1. Database (free)
1. https://supabase.com → **New project** (pick the region closest to your users, for example Frankfurt).
2. **SQL Editor → New query**: paste everything from `database-setup.sql` → **Run**. It is safe to run again.
   - Already ran it before? Run the updates you haven't run yet, in this order:
     1. `admin-and-security-update.sql`: the admin panel and the security update.
     2. `stories-and-chat-update.sql`: stories that last 24 hours, views and reactions, sharing, the archive, streaks, the question of the day, read receipts, replies and reactions in chats, and "Active now". Run it **before** you publish the new `index.html`, because the new app needs it.

## 2. Sign-in
People create an account with **email + password**. No email has to arrive, so it works on the free plan.

**Authentication → Sign In / Providers → Email**
- **Email**: on.
- **Confirm email**: **off**. Supabase's free email sender only delivers to your own team, so with this on, nobody else could finish signing up. You can switch it back on after step 6.
- Optional: set the minimum password length to 8.

**Authentication → URL Configuration**
- **Site URL**: your app's address, for example `https://bekabatuev-png.github.io/rendez-vous-demo/`
- **Redirect URLs**: the same address followed by `**`

## 3. Connect the app
**Project Settings → API Keys**: copy the **Project URL** and the **anon / publishable** key into `config.js`, then publish.
The anon key is meant to be public: what anyone can do with it is limited by the database rules.

## 4. Make yourself admin
1. Open the app and **create your account**.
2. In **SQL Editor** run (with your own email):
   `insert into public.admins (user_id) select id from auth.users where email = 'you@example.com';`
3. Open **`admin.html`** on your site (for example `https://bekabatuev-png.github.io/rendez-vous-demo/admin.html`) and sign in with the same account.

## 5. The admin panel (change things without a new version)
- **Overview**: people, online now, active today, live stories, story views and reactions today, reports, and charts for the last 14 days.
- **Live settings**: reach every open app within seconds.
  - **Announcement banner** in English and Russian (info, important or celebration).
  - **Features** on or off: stories, photos and videos, chat and nudges, calls, live location, new friends. The database enforces these too.
  - **Story review**: review everything, auto-approve text only (recommended), or auto-approve everything. Stories with phone numbers, links or bad words always wait for you.
  - **How long stories stay on the map**: 24 hours (default), 3 days, 7 days or forever. After that they move to the author's archive and stay on their profile.
  - **Question of the day**: your own question in English and Russian, or a new built-in one every day. Answers carry it as a sticker with an "Add yours" button.
  - **Blocked words**, **stories per day**, **support email**.
  - **Maintenance mode**: a "back soon" screen for everyone except admins.
  - **Update everyone**: after you publish a new version, makes every open app reload.
- **Stories**: waiting for review, live now, archive (expired) or all, with views and reactions. Approve, hide or delete. Deleting also removes the photo or video.
- **Reports**: delete the story, ban the person (1, 7 or 30 days, or forever) or dismiss. Act within 24 hours.
- **People**: search by email, @username or id; see who is online; open anyone's archive (everything they ever shared); ban, unban, delete an account.
- **Activity**: every admin action is logged.

## 6. Optional: email that really arrives
To use "forgot password" sign-in links and email confirmation, connect a free sender in
**Authentication → Emails → SMTP Settings** (Brevo: 300 emails a day free; Resend: 100 a day).
Then add `emailLinks: true` to `config.js`.

## Security built in
- Row Level Security on every table. Signed-out visitors can only read the live settings.
- People's emails are never shown to other users; anonymous stories are never linked to a profile.
- Rate limits: stories per day, 30 messages a minute, 40 uploads an hour, 50 reports a day.
- Story views and reactions are private: only the author sees who watched, and only friends by name.
- "Active now" is mutual: whoever hides their own status doesn't see anyone else's.
- No phone numbers, emails or links in chats; uploads must be images or short videos with random names.
- Admin actions only work for accounts in the `admins` table, and every one is logged.
- Banned accounts are signed out everywhere and can't sign in, post, upload, message or call.

## Calls on every network
Calls work on most Wi-Fi and mobile networks. For strict networks, add a free TURN relay (for example Metered or Twilio) to `config.js`: `turnUrls`, `turnUsername`, `turnCredential`.

## Keep in mind
- Free Supabase projects pause after 1 week without use. Upgrade when you have real users.
- Check reports every day; the App Store and Google Play require it for apps with user content.
- iPhone App Store: see **APP-STORE-GUIDE.md**.
