---
name: dashboard-demo
description: Run and visually check the Toolbox read-only dashboard (web/server.rb) in demo mode with synthetic data. Use for any dashboard UI, sign-in, passkey, or front-end change.
---

# Dashboard demo

1. In the development checkout (not `/Users/philip/code/toolbox`):

   ```sh
   bundle config set --local path .runtime/bundle
   bundle install
   ruby web/server.rb --demo
   ```

   Run the server in the background. It binds to **127.0.0.1:4179**
   (`TOOLBOX_DEMO_PORT` overrides) and serves synthetic host, container and log
   fixtures only. Production uses 127.0.0.1:4178; never touch that service.
2. Open `http://127.0.0.1:4179` in the built-in browser. Demo email sign-in
   codes are written to the private temporary file printed at startup; read the
   code from there. Demo mode sends no email and has no auth bypass.
3. Check the change at desktop and phone widths and in light and dark modes.
4. Stop the demo server when finished. Its temporary auth data is removed on exit.

Design rules:

- Match Bully Pulpit's typography, warm colors and square controls.
- Reuse the README's `assets/toolbox.svg` logo; do not invent a wordmark.
- Keep host-data APIs GET/HEAD-only; never cache metrics, logs or auth
  responses offline (check `web/public/sw.js`).
- Show free and reclaimable disk separately; Docker.raw virtual capacity is not usage.

Then run the `validate` skill.
