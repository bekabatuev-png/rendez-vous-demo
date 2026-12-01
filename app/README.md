# Rendez-vous — iPhone app

This folder is the iOS app. It wraps the same Rendez-vous web app (`www/`) in a native iPhone shell with
[Capacitor](https://capacitorjs.com), plus two native plugins: iOS location and the status bar.

- `www/` — the app itself (`index.html`, `legal.html`, `config.js`). Copy a new `index.html` here after every web update.
- `ios/` — the Xcode project (icon, splash screen, permission texts, iPhone-only, portrait).
- `capacitor.config.json` — app name and Bundle ID (`app.rendezvous.map`).

Builds run in the cloud with Codemagic (`../codemagic.yaml`), which also fills in `www/config.js`
from your Supabase keys. See `../APP-STORE-GUIDE.md` for every step.

With a Mac instead: `npm ci && npx cap sync ios && npx cap open ios`, then Product → Archive in Xcode.
