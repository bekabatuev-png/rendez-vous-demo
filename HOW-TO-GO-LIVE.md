# Rendez-vous: how to make it live (about 20 minutes)

The app has two modes:
- **Demo**: `config.js` is empty. Sample data only, and nothing is saved.
- **Real**: `config.js` has your Supabase keys. Real accounts, friends, chats and stories, shared between everyone.

## 1. Create the database (free)
1. Go to https://supabase.com, sign up, and click **New project**. Pick the region closest to your users, for example Frankfurt.
2. Open **SQL Editor → New query**. Paste everything from `database-setup.sql` and click **Run**.
   You should see "Success". It is safe to run it again later.

## 2. Turn on sign-in
**Authentication → Sign In / Providers**
- **Email**: on. Start with this one; it works right away.
- **Google** (optional): needs a free Google Cloud OAuth client. Paste its Client ID and Secret here.
- **Apple** (optional): needs an Apple Developer account ($99/year).

**Authentication → Email Templates → Magic Link**: put `{{ .Token }}` in the message so people receive the 6-digit code. For example:
`Your Rendez-vous code: {{ .Token }}`

## 3. Put your site address in Supabase
First upload the folder once (step 5) to get your Netlify address. Then:
**Authentication → URL Configuration**
- **Site URL**: `https://your-site.netlify.app`
- **Redirect URLs**: add `https://your-site.netlify.app/**`

## 4. Connect the app
**Project Settings → API**: copy the **Project URL** and the **anon public** key into `config.js`.

## 5. Publish
Go to https://app.netlify.com/drop and drag the whole `rendez-vous` folder onto the page. Each time you change a file, drag the folder again.

## 5b. Email that actually arrives (important)
Supabase's built-in email sender only allows a few emails per hour, so real users won't get their codes.
**Authentication → Emails → SMTP Settings**: connect a free sender such as Resend or Brevo.

## 6. Moderate (important)
New stories, photos and videos stay hidden until you approve them:
**Table Editor → map_pins**: set `is_approved` to `true` for good stories, and delete bad ones.
`moderation-queries.sql` has ready-made queries for this.
Reports from the app are in the **content_reports** table (`status = 'open'`); act on them within 24 hours.

## Want it on the iPhone App Store?
See **APP-STORE-GUIDE.md**.

## Before you open it to teens
- Write a short **privacy policy and rules** page. Say what is collected (email, stories, optional location) and how to delete an account.
- Set a minimum age (13+ is common), and check the rules in Tajikistan and the USA.
- Check the moderation queue every day. Reports from chats are stored in `chat_reports`.
- **Voice calls** are not active yet; they need a separate calling service.
- On the free Supabase plan, an unused project is paused after 1 week of inactivity. Upgrade when you have real users.
