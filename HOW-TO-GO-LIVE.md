# Rendez-vous: how to make it live

The app has two modes:
- **Demo**: `config.js` is empty. Nothing is saved.
- **Real**: `config.js` has your Supabase keys. Real accounts, friends, chats, calls and stories, shared between everyone.

## 1. Database (free)
1. https://supabase.com → **New project** (pick the region closest to your users, for example Frankfurt).
2. **SQL Editor → New query**: paste everything from `database-setup.sql` → **Run**. It is safe to run again.
   - Already ran it before? Run the updates you haven't run yet, in this order:
     1. `admin-and-security-update.sql`: the admin panel and the security update.
     2. `stories-and-chat-update.sql`: stories that last 24 hours, views and reactions, sharing, the archive, streaks, the question of the day, read receipts, replies and reactions in chats, and "Active now".
     3. `culture-bridge-update.sql`: the Culture Bridge, notes, poll stickers and editing messages.
     4. `username-login-update.sql`: sign up and sign in with a username instead of an email.
   - Run each update **before** you publish the `index.html` that needs it.

## 2. Sign-in
People create an account with **email + password**, or with a **username + password** (no email at all). No email has to arrive, so it works on the free plan.
A username account can't get a reset code by email; its owner changes the password in Profile while signed in.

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

## 6. "Forgot password?" with a code from Gmail
Supabase's free email only reaches your own team, so connect a Gmail account once (free, about 500 emails a day).

1. **Google account** (use a separate Gmail for the app, for example `rendezvous.app@gmail.com`):
   - https://myaccount.google.com/security → turn on **2-Step Verification**.
   - https://myaccount.google.com/apppasswords → create an app password named "Rendez-vous". Google shows 16 letters; copy them. This is not your Gmail password.
2. **Supabase → Authentication → Emails → SMTP Settings** → **Enable custom SMTP**:
   - Sender email: your Gmail address · Sender name: `Rendez-vous`
   - Host: `smtp.gmail.com` · Port: `465`
   - Username: your Gmail address · Password: the 16-letter app password
3. **Supabase → Authentication → Emails → Templates → Reset Password**:
   - Subject: `Your Rendez-vous code`
   - Body:
     ```html
     <h2>Rendez-vous</h2>
     <p>Your code to set a new password:</p>
     <p style="font-size:32px;font-weight:bold;letter-spacing:6px">{{ .Token }}</p>
     <p>If you didn't ask for it, just ignore this email.</p>
     ```
4. **Supabase → Authentication → Rate Limits**: emails per hour, for example 30.
5. **Admin panel → Live settings → Features → "Password reset by email code"**: turn it on. "Forgot password?" appears on the sign-in screen.

Signed-in people can always change their password in **Profile → Change password**.

## Culture Bridge (for exchange programs like FLEX)
- **Theme of the week** for everyone in the world: holidays, food, school, music, family, places, language, sports. Facts about Tajikistan and the USA side by side.
- Teens answer with a story; answers are grouped by country (🇹🇯 / 🇺🇸 / 🌍) and stay on the Bridge for 30 days.
- **Tajik word of the day** with pronunciation.
- **Make a friend in another country**: only people who turned on "Open to culture exchange" can be found. A hello note goes with the friend request, and nobody becomes a friend until they accept.
- The admin Overview shows Culture Bridge answers this week, people open to exchange and the number of countries.

## Security built in
- Row Level Security on every table. Signed-out visitors can only read the live settings.
- People's emails are never shown to other users; anonymous stories are never linked to a profile.
- Rate limits: stories per day, 30 messages a minute, 40 uploads an hour, 50 reports a day.
- Story views and reactions are private: only the author sees who watched, and only friends by name.
- "Active now" is mutual: whoever hides their own status doesn't see anyone else's.
- Notes, poll answers, hello notes and edited messages go through the same filter: no phone numbers, emails, links or rude words.
- No phone numbers, emails or links in chats; uploads must be images or short videos with random names.
- Admin actions only work for accounts in the `admins` table, and every one is logged.
- Banned accounts are signed out everywhere and can't sign in, post, upload, message or call.

## Calls on every network
Calls work on most Wi-Fi and mobile networks. For strict networks, add a free TURN relay (for example Metered or Twilio) to `config.js`: `turnUrls`, `turnUsername`, `turnCredential`.

## Keep in mind
- Free Supabase projects pause after 1 week without use. Upgrade when you have real users.
- Check reports every day; the App Store and Google Play require it for apps with user content.
- iPhone App Store: see **APP-STORE-GUIDE.md**.
