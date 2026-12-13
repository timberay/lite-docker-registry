# Tool Definition

Development tools, commands, and environment configuration.

## Common Commands

### Setup & Server

```bash
bin/setup                    # Full project setup
bin/dev                      # Run dev server (Procfile.dev: Puma + tailwindcss:watch)
bin/rails console            # Rails console
```

### Database

```bash
bin/rails db:prepare              # Create + migrate (idempotent — safe default)
bin/rails db:migrate              # Run pending migrations
bin/rails db:rollback             # Rollback last migration
bin/rails db:seed                 # Run db/seeds.rb (keep it idempotent; no records yet)
bin/rails db:seed:replant         # Truncate + reseed (used by bin/ci to verify seed correctness)
bin/rails db:reset                # DROP + recreate + migrate + seed — destroys data; dev only
```

`db:reset` and `db:seed:replant` are destructive — never run them against shared/production environments.

### Linting & Code Quality

```bash
bin/rubocop                  # Check style (rubocop-rails-omakase)
bin/rubocop -a               # Auto-fix
```

### Security Audits

```bash
bin/brakeman --quiet --no-pager --exit-on-warn --exit-on-error
bin/bundler-audit
bin/importmap audit
```

### Testing

```bash
bin/rails test                              # Run all tests
bin/rails test test/models/foo_test.rb      # Single file
bin/rails test test/models/foo_test.rb:42   # Single test by line
```

### E2E / Browser Automation

E2E tests use the Node-based Playwright runner (`@playwright/test` in `package.json`, specs in `e2e/`, settings in `playwright.config.js`):

```bash
npm install
npx playwright test          # or: npm run test:e2e
```

The config runs `bin/prepare-e2e` and starts the Rails server with `USE_MOCK_REGISTRY=true`, which mounts the test-only `POST /testing/sign_in` in development. Node is used only for E2E; application JavaScript is served through importmap-rails. There is no `test/system/` suite.

### CI Pipeline

```bash
bin/ci    # Runs the steps defined in config/ci.rb
```

Pipeline steps (see `config/ci.rb`): `bin/setup --skip-server` → `bin/rubocop` → `shellcheck script/ops/*.sh` → `bin/bundler-audit` → `bin/importmap audit` → `bin/brakeman` → `bin/rails test` → `RAILS_ENV=test bin/rails db:seed:replant`.

### Assets & Dependencies

```bash
bin/rails assets:precompile  # Build production assets
bin/importmap pin <package>  # Add JS dependency via importmap
```

### Background Jobs

```bash
bin/jobs                     # Start Solid Queue worker (Rails 8 default)
```

### Deployment

```bash
kamal setup                  # Initial server provisioning
kamal deploy                 # Zero-downtime deployment
kamal app logs               # View application logs
```

The single-host distribution is `docker-compose.yml` + `install.sh` (Rails app + Caddy auto-HTTPS) — see [docs/INSTALL.md](../INSTALL.md). For a one-off image build, run `docker build -t lite_docker_registry .` and start it directly. Multi-server / zero-downtime deploys use Kamal (above).

## Environment Configuration

The app reads plain environment variables; development runs without setting any. It does not load `.env` in development or test: `.env` (template: `.env.example`) belongs to the Docker Compose install. Kamal deployments set variables in the `env:` block of `config/deploy.yml`. See [README → Configuration](../../README.md#configuration).

### Credentials Management

```bash
bin/rails credentials:edit   # config/credentials.yml.enc, shared by all environments
```

- Never commit sensitive information to `.env`
- Use Rails credentials for API keys, OAuth client secrets, and any production credentials
