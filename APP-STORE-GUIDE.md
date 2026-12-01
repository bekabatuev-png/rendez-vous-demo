# Rendez-vous → App Store: step by step

The iPhone app is ready in the `app/` folder. It is the same Rendez-vous, wrapped as a real iOS app, with an icon, a splash screen, iOS location permission and iPhone-only portrait layout.
It also has what Apple requires from social apps:
- report stories and people;
- block people;
- delete your account inside the app;
- privacy policy and terms;
- a filter for insults and personal information;
- a moderation queue.

**You need:** an Apple Developer account ($99/year), a free Supabase project, and a free Codemagic account. **You do not need a Mac.**
Expect about 1–2 days in total. Most of that is waiting for Apple: account approval and app review, which usually takes 1–3 days.

---

## 1. Join the Apple Developer Program
1. On your iPhone, open the **Apple Developer** app, or go to https://developer.apple.com/programs/enroll/
2. Enroll as an **Individual** with your Apple ID (two-factor authentication must be on) and pay $99.
   - "Individual" shows your own name as the seller on the App Store.
   - "Organization" needs a registered company and a D-U-N-S number.
3. Approval usually takes from a few hours to 2 days.

## 2. Make the real backend (if you haven't yet)
Follow `HOW-TO-GO-LIVE.md`. The important parts:
- Supabase → SQL Editor → paste **`database-setup.sql`** → Run. It now also includes reports, blocks and account deletion.
- Authentication → Providers → **Email** on. In the email template, include `{{ .Token }}` (the 6-digit code).
- **Set up your own email sender.** This is important. Supabase's built-in email only sends a few emails per hour, so real users would not get their codes.
  Authentication → Emails → SMTP Settings → use a free sender such as **Resend** or **Brevo**.

## 3. Create a test account for Apple's reviewers
Apple cannot receive your email codes, so give them an account with a password:
1. Supabase → Authentication → Users → **Add user** → *Create new user*.
2. Use an email like `review@yourdomain.com`, a password, and tick **Auto confirm user**.
3. In the app, the reviewer taps *Continue with email* → **"Have a password? Sign in with password"**.
   Try it yourself in TestFlight first.

## 4. Create the app in App Store Connect
1. https://developer.apple.com/account → **Identifiers** → **+** → *App IDs* → *App*.
   Bundle ID: **`app.rendezvous.map`** (explicit). Tick no extra capabilities.
   - If that ID is taken, pick your own, e.g. `com.yourname.rendezvous`. Then change it in `app/capacitor.config.json`, `codemagic.yaml`, and in `app/ios/App/App.xcodeproj/project.pbxproj` (search `app.rendezvous.map`).
2. https://appstoreconnect.apple.com → **Apps** → **+ New App**:
   - Platform: iOS
   - Name: **Rendez-vous: Feelings Map**. The name must be unique on the App Store. If it's taken, try "Rendez-vous Map".
   - Primary language: English
   - Bundle ID: the one above
   - SKU: `rendezvous-001`
3. **Users and Access → Integrations → App Store Connect API → Team Keys → +**
   - Name: `Codemagic`, Access: **App Manager**.
   - Download the `.p8` file. Apple lets you download it **only once**.
   - Note the **Issuer ID** and **Key ID**.

## 5. Build the app in the cloud with Codemagic
1. https://codemagic.io → sign up with **GitHub** → **Add application** → pick `rendez-vous-demo` → *Other* project type.
   Codemagic finds `codemagic.yaml` by itself.
2. **Team settings → Integrations → Developer Portal → Connect:**
   - Name it exactly **`Rendez-vous ASC`**.
   - Enter the Issuer ID and Key ID, and upload the `.p8`.
3. **App → Environment variables → add a group named `rendezvous`** with:
   - `SUPABASE_URL`: your Project URL
   - `SUPABASE_ANON_KEY`: your anon public key
   - `SUPPORT_EMAIL`: an email you read; it is shown in the app and the privacy policy.
4. **Start new build → workflow "Rendez-vous · iPhone → TestFlight".**
   It takes about 15 minutes. Codemagic creates the certificates and uploads the build to TestFlight automatically.
   The free plan includes 500 build minutes per month, which is plenty.

## 6. Test on your iPhone
1. Install **TestFlight** from the App Store.
2. App Store Connect → your app → **TestFlight** → add yourself as an internal tester. The build appears in TestFlight about 10 minutes after upload.
3. Check these:
   - sign in by email code, and with the test password;
   - location prompt, map, posting a story with a photo;
   - friends, chat;
   - report and block;
   - **You → Delete account**.

## 7. Fill in the App Store page
App Store Connect → your app → **App Store** tab → version 1.0.

**Screenshots:** 6.9-inch iPhone, 3–10 images, 1320 × 2868 px.
- Take them on an iPhone Pro Max in TestFlight (side button + volume up), or ask me to make them once your live app is online.
- Good screens to show: the map with pins, stories, City Mood, friends, and Share a feeling.
- iPad screenshots are **not** needed (the app is iPhone-only).

### Texts — English
- **Name:** Rendez-vous: Feelings Map
- **Subtitle (30):** Share how places make you feel
- **Promotional text:** See how your city feels today — and find someone on the other side of the world who feels the same.
- **Description:**
  > Rendez-vous is a map of feelings. Tap any place and share in a few words how it makes you feel — joy, calm, loneliness, fear, inspiration or anger. Stories are anonymous unless you choose to show your avatar.
  >
  > • A living emotional map of your city and of the whole world
  > • City Mood: see how your area feels today, and read stories from teens far away who feel the same
  > • Instagram-style stories with photos and short videos
  > • Friends: add people by @username or friend code, see their stories, chat privately, and share your location only if you both want to
  > • Rate places, explore cities, light and dark themes, English and Russian
  >
  > Built for safety: story locations are rounded to about 100 m, every story is reviewed before it appears, private accounts by default, live location is off by default and only for mutual friends, and you can report or block anyone at any time.
  >
  > Started as a cultural bridge between Dushanbe and the USA, now open to the world.
- **Keywords (100):** `feelings,emotions,map,stories,teens,friends,exchange,culture,mood,city,anonymous,diary,places,FLEX`
- **Support URL:** https://github.com/bekabatuev-png/rendez-vous-demo
- **Privacy Policy URL:** https://bekabatuev-png.github.io/rendez-vous-demo/legal.html
- **Category:** Social Networking (secondary: Lifestyle)
- **Copyright:** 2026 Your Name

### Texts — Russian (add the localization "Russian")
- **Название:** Rendez-vous: карта чувств
- **Подзаголовок:** Чувства в каждом месте
- **Описание:**
  > Rendez-vous — карта чувств. Нажми на любое место и расскажи в паре слов, что ты здесь чувствуешь: радость, спокойствие, одиночество, страх, вдохновение или злость. Истории анонимны, если ты сам(а) не решишь показать аватар.
  >
  > • Живая карта эмоций твоего города и всего мира
  > • Настроение города: узнай, что чувствует твой район сегодня, и прочитай истории подростков с другого конца света, которые чувствуют то же самое
  > • Истории как в Instagram — с фото и короткими видео
  > • Друзья: добавляй по @нику или коду, смотри их истории, переписывайся и делись геолокацией только по взаимному согласию
  > • Оценки мест, города мира, светлая и тёмная тема, русский и английский
  >
  > Безопасность: место истории округляется до ~100 м, каждая история проверяется, аккаунт закрыт по умолчанию, геолокация выключена по умолчанию и видна только взаимным друзьям, на любого можно пожаловаться или заблокировать.
- **Ключевые слова:** `чувства,эмоции,карта,истории,подростки,друзья,обмен,культура,настроение,город,анонимно,дневник`

### App Privacy (the "nutrition label")
Answer **Yes, we collect data**. Mark all of these as *Linked to the user*, *used for App Functionality*, and **not** used for tracking:
- **Contact Info → Email Address**
- **Location → Precise Location** and **Coarse Location**
- **User Content → Photos or Videos**, **Other User Content** (stories, messages), **Customer Support**
- **Identifiers → User ID**

Tracking: **No**. Advertising: **None**.

### Age rating
Answer honestly:
- User-generated content: **Yes**
- Messaging / chat: **Yes**
- Unrestricted web access: **No**
- Advertising: **No**
- Everything about violence, sexual content, gambling and so on: **None**

Apple calculates the rating, most likely **13+** or **16+**. Do not choose the "Kids" category.

### App Review Information
- **Sign-in required:** Yes. Enter the test email and password from step 3.
- **Notes** (paste and adjust):
  > Rendez-vous is a map where teens share short stories about how places make them feel.
  > Sign in: tap "Continue with email" → "Have a password? Sign in with password" and use the account above.
  > Safety: every story/photo/video is held for moderation before it is public; chat and stories are filtered for insults and personal information. Report: "⋯" on any story or profile. Block: "⋯" on a profile → Block (removes friendship, chats, requests). Moderators review reports within 24 hours.
  > Account deletion: You tab → Delete account (type DELETE).
  > Location: used to show the map around the user and to place stories (rounded to ~100 m). Live location sharing is optional, off by default and visible only to mutual friends.
  > Voice calls: only between mutual friends, while both have the app open (Friend profile → Call). The app asks for microphone access only when a call starts.

Then press **Add for Review → Submit**.

---

## Why Apple might reject it, and what is already done
| Apple rule | What Rendez-vous has |
|---|---|
| 1.2 User-generated content | Moderation before publishing, insult and personal-info filter, Report on stories and profiles, Block, community rules, contact email |
| 5.1.1(v) Account deletion | You → Delete account (removes everything) |
| 5.1.1 Privacy | Privacy policy in the app and online, clear permission texts, location only when needed |
| 4.8 Login services | The iPhone app uses email sign-in only, so "Sign in with Apple" is not required |
| 2.1 App completeness | Must connect to your **real** Supabase (Codemagic fills in the keys). A demo build would be rejected. |
| 4.2 Minimum functionality | A full native-feeling app: map, stories, camera, location, friends, chat, themes |

**Your duty after launch:** check the moderation queue (`map_pins` where `is_approved = false`) and the reports (`content_reports` where `status = 'open'`) every day. Apple expects action on reports within 24 hours.

## Updating the app later
1. Change the web app and rebuild it. Ask me, and I'll put the new `index.html` into `app/www/`.
2. Push to GitHub, then start a new Codemagic build. It gets the next build number automatically.
3. In App Store Connect, create version 1.1, pick the new build, and submit.
