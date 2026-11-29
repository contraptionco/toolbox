---
name: validate
description: Run Toolbox's local validation suite (Ruby unit tests, browser script checks, dashboard browser tests, heartbeat syntax, Bully Pulpit guard tests, whitespace check) from a development checkout. Use before committing or opening a PR, and after any code change.
---

# Validate a Toolbox change

Run these from the development worktree or clone, never from
`/Users/philip/code/toolbox`. First confirm the location:

```sh
test "$(git rev-parse --show-toplevel)" != /Users/philip/code/toolbox || { echo 'Refusing: production checkout'; exit 1; }
```

Then run each check (they mirror `.github/workflows/test.yml`):

```sh
bundle install
bundle exec ruby -Itest -e 'Dir["test/**/*_test.rb"].sort.each { |file| require_relative file }'
node --check web/public/app.js
node --check web/public/auth.js
node --check web/public/sw.js
node --test test/dashboard_browser_test.js
zsh -n heartbeat.sh
python3 -m unittest discover -s deployments/bully-pulpit -p 'test_*.py'
git diff --check
```

Rules:

- Tests use temporary repositories/directories and fake service commands. They
  must never need production Docker, 1Password, network services, or credentials.
  If a test seems to need any of those, fix the test, not the guard.
- Never run `toolbox.rb`, `heartbeat.sh`, installers, or backup scripts against
  real services to "test" a change.
- Report failures with their output. Do not describe a skipped check as passing.
