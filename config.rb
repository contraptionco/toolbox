require 'etc'

module Config
  #-----------------------------------------------------------------------------------
  # SYSTEM PATHS - Automatically detected, should work on most systems (OK TO LEAVE AS IS)
  #-----------------------------------------------------------------------------------

  # Current username - automatically detected from system
  USER = ENV['USER'] || Etc.getlogin || Etc.getpwuid.name

  # User's home directory - automatically detected
  HOME_DIR = ENV['HOME'] || "/Users/#{USER}"

  # Data storage location - where persistent data will be stored
  # CHANGE THIS if you want to store data elsewhere
  DATA_DIR = "#{HOME_DIR}/data"

  # Code repositories location - where git repos will be cloned
  # CHANGE THIS if you want to store code elsewhere
  CODE_DIR = "#{HOME_DIR}/code"

  # Ignored local state for deployment markers and runtime environment files.
  RUNTIME_DIR = File.expand_path('.runtime', __dir__)

  # Native read-only host data, with first-party owner authentication and OAuth.
  # Credentials are provisioned from 1Password into a private runtime file.
  DASHBOARD = {
    enabled: true,
    hostname: 'toolbox.contraption.co',
    port: 4178,
    auth_item: 'Toolbox Dashboard',
    auth_field: 'CONFIG',
    auth_data_dir: "#{DATA_DIR}/toolbox-dashboard"
  }.freeze

  #-----------------------------------------------------------------------------------
  # NETWORK CONFIGURATION
  #-----------------------------------------------------------------------------------

  # Docker network name (OK TO LEAVE AS IS)
  # All containers will be connected to this network to communicate with each other
  NETWORK_NAME = 'toolbox_network'

  #-----------------------------------------------------------------------------------
  # 1PASSWORD CONFIGURATION - IMPORTANT TO REVIEW
  #-----------------------------------------------------------------------------------

  # 1Password vault ID where secrets are stored (CHANGE THIS to your vault ID)
  # Find this in 1Password by going to Settings > Vaults and looking at the vault's URL
  OP_VAULT = 'ao6pgbthqnu4expub6pdb4z3oa'

  #-----------------------------------------------------------------------------------
  # UPTIME ROBOT CONFIGURATION - OPTIONAL
  #-----------------------------------------------------------------------------------

  # Configuration for Uptime Robot healthcheck (CHANGE THIS to your Uptime Robot settings)
  # Retrieves the URL from 1Password to ping the Uptime Robot monitoring service
  # To disable Uptime Robot, set this to nil or remove this section entirely
  UPTIME_ROBOT = {
    url_source: { type: '1password', item: 'UptimeRobot', field: 'url' }
  }
  # UPTIME_ROBOT = nil  # Uncomment this line and comment out the above to disable Uptime Robot

  #-----------------------------------------------------------------------------------
  # DOCKER SERVICES - CUSTOMIZE THESE BASED ON YOUR NEEDS
  #-----------------------------------------------------------------------------------

  # List of Docker containers to run
  # Each entry defines a container configuration
  DOCKER_SERVICES = [
    # PostgreSQL Database (MODIFY OR REMOVE if not needed)
    {
      name: 'postgres',                                      # Container name
      image: 'pgvector/pgvector:pg17',                       # Docker image to use (specific version recommended)
      ports: ['5432:5432'],                                  # Port mapping (host:container)
      volumes: ["#{DATA_DIR}/postgres:/var/lib/postgresql/data"], # Data persistence
      environment: { # Environment variables
        # Credentials retrieved from 1Password (CHANGE THESE to your 1Password items)
        POSTGRES_USER: { type: '1password', item: 'Postgres Docker', field: 'username' },
        POSTGRES_PASSWORD: { type: '1password', item: 'Postgres Docker', field: 'password' },
        POSTGRES_MAX_CONNECTIONS: '1000'
      },
      auto_update: true                                      # Whether to auto-update when image tag changes
    }
  ]

  #-----------------------------------------------------------------------------------
  # GIT-BASED SERVICES - CUSTOMIZE THESE BASED ON YOUR NEEDS
  #-----------------------------------------------------------------------------------

  # Services that are based on Git repositories
  # These can be code that gets built and deployed, or code that runs in containers
  GIT_SERVICES = [
    {
      name: 'bully-pulpit-production',
      repo_url: 'git@github.com:philipithomas/bully-pulpit.git',
      local_path: "#{CODE_DIR}/bully-pulpit-production",
      branch: 'main',
      # Merging configuration alone cannot start a second production writer.
      enabled_if: "#{DATA_DIR}/bully-pulpit/enabled.json",
      env_config: { type: '1password', item: 'Bully Pulpit Production', field: 'ENV' },
      env_file_path: "#{DATA_DIR}/bully-pulpit/secrets/app.env",
      build_cmd: "python3 #{CODE_DIR}/toolbox/deployments/bully-pulpit/deploy.py prepare",
      release_environment: true,
      release_inputs: %w[compose.yml analytics.compose.yml nginx.conf scheduler.py deploy.py secrets.py].map { |file| "#{CODE_DIR}/toolbox/deployments/bully-pulpit/#{file}" },
      use_compose: true,
      compose_file: "#{DATA_DIR}/bully-pulpit/compose.json",
      compose_readiness_services: %w[app proxy scheduler],
      compose_optional_readiness_services: %w[analytics],
      after_deploy_command: "python3 #{CODE_DIR}/toolbox/deployments/bully-pulpit/deploy.py record",
      dashboard: {
        container_name: 'bully-pulpit-production',
        one_shot_containers: ['bully-pulpit-production-migrate']
      },
      auto_update: true
    },
    {
      name: 'postcard',                                          # Service name
      repo_url: 'git@github.com:contraptionco/postcard.git',     # CHANGE THIS to your repository
      local_path: "#{CODE_DIR}/postcard",                        # Where to clone the repo
      branch: 'main',                                            # Production deploys only from main
      # Environment configuration from 1Password
      env_config: { type: '1password', item: 'Postcard', field: 'env' },
      container_config: { # Container configuration after build
        image_name: 'postcard', # Docker image name to create
        ports: ['3000:3000'],                                # Port mapping (host:container)
        environment: {                                       # Environment variables
          DATABASE_URL: { type: '1password', item: 'Postcard', field: 'DATABASE_URL' },
          RAILS_MASTER_KEY: { type: '1password', item: 'Postcard', field: 'RAILS_MASTER_KEY' },
          ADMIN_CHAT_URL: { type: '1password', item: 'Postcard', field: 'ADMIN_CHAT_URL' },
          APP_MODE: 'MULTIUSER',
          RAILS_ENV: 'production'                            # Environment setting
        },
        cmd: 'bundle exec puma -C config/puma.rb',           # Command to run in the container
        healthcheck: {
          test: "curl --fail --silent --show-error --max-time 4 --header 'X-Forwarded-Proto: https' http://127.0.0.1:3000/.postcard >/dev/null",
          interval: '30s',
          timeout: '5s',
          retries: 3,
          start_period: '30s',
          readiness_timeout: 90,
          readiness_interval: 2
        }
      },
      auto_update: true                                      # Whether to auto-update when repo changes
    },
    {
      name: 'quesogpt',                                      # Service name
      repo_url: 'git@github.com:contraptionco/quesogpt.git', # Git repo
      local_path: "#{CODE_DIR}/quesogpt",                    # Where to clone the repo
      container_config: {                                    # Container configuration after build
        image_name: 'quesogpt',                              # Docker image name to create
        ports: ['3001:3000'],                                # Map host 3001 -> container 3000
        environment: {                                       # Environment variables from 1Password
          CHROMA_TENANT:   { type: '1password', item: 'quesogpt', field: 'CHROMA_TENANT' },
          CHROMA_DATABASE: { type: '1password', item: 'quesogpt', field: 'CHROMA_DATABASE' },
          CHROMA_API_KEY:  { type: '1password', item: 'quesogpt', field: 'CHROMA_API_KEY' },
          OPENAI_API_KEY:  { type: '1password', item: 'quesogpt', field: 'OPENAI_API_KEY' },
          CHROMA_URL:      { type: '1password', item: 'quesogpt', field: 'CHROMA_URL' }
        }
      },
      auto_update: true                                      # Whether to auto-update when repo changes
    },
    {
      name: 'fonts',                                         # Service name
      repo_url: 'git@github.com:contraptionco/fonts.git',    # Git repo
      local_path: "#{CODE_DIR}/fonts",                       # Where to clone the repo
      container_config: {                                    # Container configuration after build
        image_name: 'fonts',                                 # Docker image name to create
        ports: ['3002:80']                                   # Map host 3002 -> container 80 (nginx default)
      },
      auto_update: true                                      # Whether to auto-update when repo changes
    },
    {
      name: 'wedding-next',                                      # Service name
      repo_url: 'git@github.com:philipithomas/wedding-next.git', # Git repo
      local_path: "#{CODE_DIR}/wedding-next",                    # Where to clone the repo
      container_config: {                                        # Container configuration after build
        image_name: 'wedding-next',                              # Docker image name to create
        ports: ['3006:3000']                                     # Map host 3006 -> container 3000
      },
      auto_update: true                                          # Whether to auto-update when repo changes
    },
    {
      name: 'redirects',                                       # Service name
      repo_url: 'git@github.com:philipithomas/redirects.git',  # Git repo
      local_path: "#{CODE_DIR}/redirects",                      # Where to clone the repo
      container_config: {                                       # Container configuration after build
        image_name: 'redirects',                                # Docker image name to create
        ports: ['3005:80']                                      # Map host 3005 -> container 80 (nginx default)
      },
      auto_update: true                                         # Whether to auto-update when repo changes
    },
    {
      name: 'printing-press',                                # Service name
      repo_url: 'git@github.com:philipithomas/printing-press.git', # Git repo
      local_path: "#{CODE_DIR}/printing-press",              # Where to clone the repo
      container_config: {                                    # Container configuration after build
        image_name: 'printing-press',                        # Docker image name to create
        ports: ['4242:8080'],                                # Map host 4242 -> container 8080
        environment: {                                       # Environment variables from 1Password
          DATABASE_URL: { type: '1password', item: 'printing-press', field: 'DATABASE_URL' },
          M2M_API_KEY: { type: '1password', item: 'printing-press', field: 'M2M_API_KEY' },
          AWS_ACCESS_KEY_ID: { type: '1password', item: 'printing-press', field: 'AWS_ACCESS_KEY_ID' },
          AWS_SECRET_ACCESS_KEY: { type: '1password', item: 'printing-press', field: 'AWS_SECRET_ACCESS_KEY' },
          AWS_REGION: { type: '1password', item: 'printing-press', field: 'AWS_REGION' },
          SES_FROM_EMAIL: { type: '1password', item: 'printing-press', field: 'SES_FROM_EMAIL' },
          EMAIL_BACKEND: 'ses',
          SITE_URL: 'https://philipithomas.com',
          HOST: '0.0.0.0',
          PORT: '8080'
        }
      },
      auto_update: true                                      # Whether to auto-update when repo changes
    },
    {
      name: 'trivet',                                        # Service name
      repo_url: 'git@github.com:contraptionco/trivet.git',   # Git repo
      local_path: "#{CODE_DIR}/trivet",                      # Where to clone the repo
      container_config: {                                    # Container configuration after build
        image_name: 'trivet',                                # Docker image name to create
        ports: ['3003:3000'],                                # Map host 3003 -> container 3000 (Trivet default)
        environment: {                                       # Environment variables from 1Password
          DATABASE_URL: { type: '1password', item: 'trivet', field: 'DATABASE_URL' },
          GOOGLE_OAUTH_CLIENT_ID: { type: '1password', item: 'trivet', field: 'GOOGLE_OAUTH_CLIENT_ID' },
          GOOGLE_OAUTH_CLIENT_SECRET: { type: '1password', item: 'trivet', field: 'GOOGLE_OAUTH_CLIENT_SECRET' },
          TRIVET_SESSION_SECRET: { type: '1password', item: 'trivet', field: 'TRIVET_SESSION_SECRET' },
          TRIVET_PUBLIC_BASE_URL: { type: '1password', item: 'trivet', field: 'TRIVET_PUBLIC_BASE_URL' },
          PORT: '3000'
        }
      },
      auto_update: true                                      # Whether to auto-update when repo changes
    },
    {
      name: 'manual',
      repo_url: 'git@github.com:philipithomas/manual.git',
      local_path: "#{CODE_DIR}/manual",
      branch: 'main',
      env_config: { type: '1password', item: 'manual', field: 'ENV' },
      # Both images are built from the verified release snapshot, without secrets.
      build_cmd: 'docker build --target tools --tag manual-migrate . && docker build --target runner --tag manual-app .',
      use_compose: true,
      dashboard: { container_name: 'manual-app-1', one_shot_containers: ['manual-migrate-1'] },
      compose_override: {
        services: {
          migrate: {
            container_name: 'manual-migrate-1',
            pull_policy: 'never',
            logging: { driver: 'local', options: { 'max-size' => '10m', 'max-file' => '3' } }
          },
          app: {
            container_name: 'manual-app-1',
            pull_policy: 'never',
            # This Mac's nonsecret LAN device settings belong to its deployment.
            # Keep credentials in the 1Password ENV field, supplied at runtime.
            environment: {
              AWAIR_LOCAL_URL: 'http://awair-elem-1425e2.local',
              AWAIR_DEVICE_MAC: '70:88:6B:14:25:E2',
              HUE_BRIDGE_URL: 'https://0017886136a4.local',
              HUE_BRIDGE_ID: '001788FFFE6136A4'
            },
            logging: { driver: 'local', options: { 'max-size' => '10m', 'max-file' => '3' } }
          }
        },
        networks: {
          default: { external: true, name: NETWORK_NAME }
        }
      },
      auto_update: true
    },
    {
      name: 'uniease-homekit',
      repo_url: 'git@github.com:philipithomas/uniease-homekit.git',
      local_path: "#{CODE_DIR}/uniease-homekit",
      branch: 'main',
      # Merging configuration alone must not start a second bridge beside the
      # standalone LaunchAgent. Create this marker after retiring that job.
      enabled_if: "#{DATA_DIR}/uniease-homekit/enabled.json",
      # Both fields arrive as one CSV row, which Compose mounts as a secret file.
      env_config: { type: '1password', item: 'UniEase', field: 'username,password' },
      env_file_path: "#{DATA_DIR}/uniease-homekit/login.csv",
      # The licensed player archive is not in Git. The build verifies its checksums.
      build_cmd: "UNIEASE_VENDOR_DIR='#{DATA_DIR}/uniease-homekit/vendor' python3 probe bridge-build",
      use_compose: true,
      dashboard: { container_name: 'uniease-homekit-bridge' },
      auto_update: true
    }
  ]

  #-----------------------------------------------------------------------------------
  # SCRIPTS - OPTIONAL AUTOMATIONS
  #-----------------------------------------------------------------------------------

  SCRIPTS = [
    {
      name: 'postgres_backup',
      type: 'ruby',
      description: 'Export Postgres databases and upload to S3',
      require: 'scripts/postgres_backup',
      class_name: 'Scripts::PostgresBackup',
      method: :run,
      enabled: true
    }
  ]

  #-----------------------------------------------------------------------------------
  # SYSTEM SERVICES - CUSTOMIZE THESE BASED ON YOUR NEEDS
  #-----------------------------------------------------------------------------------

  # Additional native services. Netdata is retired; host metrics come directly
  # from the Toolbox dashboard, which has its own LaunchAgent lifecycle.
  SYSTEM_SERVICES = []

  # Additional Compose containers observed by the dashboard. Their lifecycle
  # belongs to the reviewed production deployment; the dashboard never starts,
  # rebuilds or updates them. Retired pilot containers are not expected.
  COMPOSE_APPLICATIONS = [
    { name: 'bully-pulpit-production-companions', containers: ['bully-pulpit-production-proxy', 'bully-pulpit-production-scheduler'] },
    { name: 'bully-pulpit-production-analytics', containers: ['bully-pulpit-production-analytics'], enabled_if: "#{DATA_DIR}/bully-pulpit/analytics" }
  ].freeze

  # Release images kept by count rather than only by age. Each Bully Pulpit
  # release adds about 3 GB of unique layers and main can deploy several times a
  # day, so a seven-day age limit alone kept roughly 50 GB of old releases.
  # Images used by any container or named by a deployment record are always kept.
  RELEASE_IMAGE_RETENTION = [
    {
      repository: 'bully-pulpit-production',
      keep: 3,
      protected_records: %w[deployment.json previous-deployment.json pending-deployment.json]
        .map { |file| "#{DATA_DIR}/bully-pulpit/#{file}" }
    }
  ].freeze

  #-----------------------------------------------------------------------------------
  # CLOUDFLARE TUNNEL CONFIGURATION - REQUIRED
  #-----------------------------------------------------------------------------------

  # Cloudflare tunnel settings (REQUIRED - the entire toolbox depends on this)
  # You must have a Cloudflare tunnel configured for this to work properly
  TUNNEL_CONFIG = {
    # Path to the tunnel config file (CHANGE THIS to your tunnel config path)
    config_path: "#{CODE_DIR}/toolbox/config.yml",
    # Name of the tunnel (CHANGE THIS to your tunnel name)
    tunnel_name: 'toolbox',
    # Path to log file (OK TO LEAVE AS IS)
    log_file: "#{CODE_DIR}/toolbox/tunnel.log"
  }

  #-----------------------------------------------------------------------------------
  # TELEMETRY CONFIGURATION - OPTIONAL
  #-----------------------------------------------------------------------------------

  # Set to true to disable anonymous telemetry collection
  # This helps us understand how many people are using Toolbox
  DISABLE_ANONYMOUS_TELEMETRY = false
end
