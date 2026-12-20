#!/usr/bin/env python3
"""Prepare a verified Toolbox release; activate only after the final cloud copy."""
import argparse
import datetime
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path('/Users/philip/data/bully-pulpit')
HERE = Path(__file__).resolve().parent
DEPLOY_FREE_BYTES = 10 * 1024**3
PUBLIC_BUILD_KEYS = ('NEXT_PUBLIC_TURNSTILE_SITE_KEY', 'NEXT_PUBLIC_GOOGLE_CLIENT_ID',
                     'NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY', 'PHONE_NUMBER')
SPEC = importlib.util.spec_from_file_location('bully_secret_rules', HERE / 'secrets.py')
secret_rules = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(secret_rules)


def command(args, *, env=None, cwd=None, log=None, timeout=3600):
    result = subprocess.run(args, env=env, cwd=cwd, stdout=log or subprocess.PIPE,
                            stderr=log or subprocess.PIPE, text=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f'{args[0]} failed; inspect the private deployment log')
    return result.stdout or ''


def read_env(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_mode & 0o077:
        raise RuntimeError('Runtime environment must be a regular private file (0600)')
    return secret_rules.parse_env(path.read_text())


def acquire_release_lock(root):
    fd = os.open(root / 'deploy.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    lock = os.fdopen(fd, 'w')
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock.close()
        raise RuntimeError('Another local release is already in progress') from None
    return lock


def atomic_record(path, data):
    secret_rules.write_private(path, json.dumps(data, indent=2) + '\n')


def copy_identity(root):
    marker = root / 'database-copy.json'
    if marker.is_symlink() or not marker.is_file():
        raise RuntimeError('A verified final cloud database copy is required')
    report = json.loads(marker.read_text())
    if report.get('verified') is not True or report.get('application_database') != 'bully_pulpit':
        raise RuntimeError('A verified final cloud database copy is required')
    digest = report.get('source_sha256', '')
    if not re.fullmatch(r'[a-f0-9]{64}', digest):
        raise RuntimeError('Database copy is missing its source archive identity')
    return digest


def validate_activation(root, env):
    digest = copy_identity(root)
    enabled = json.loads((root / 'enabled.json').read_text())
    if enabled.get('copy_sha256') != digest:
        raise RuntimeError('Enable marker does not match the verified cloud copy')
    if env['DEPLOYMENT_ROLE'] == 'primary':
        marker = root / 'primary.json'
        if not marker.is_file() or json.loads(marker.read_text()).get('copy_sha256') != digest:
            raise RuntimeError('Primary deployment needs the explicit final-copy activation marker')
    return digest


def freeze_files(directory, contents):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    for name, content in contents.items():
        path = directory / name
        if path.exists() and path.read_text() != content:
            raise RuntimeError('Immutable infrastructure release changed')
        if not path.exists(): secret_rules.write_private(path, content)
        # The unprivileged nginx UID must read its public configuration. The
        # enclosing release directory remains private on the host.
        if name in ('nginx.conf', 'scheduler.py'): path.chmod(0o644)


def analytics_capable(source):
    marker = source / 'services/analytics/capabilities.json'
    if not marker.exists():
        return False
    if marker.is_symlink():
        raise RuntimeError('Unsupported analytics capability manifest')
    capability = json.loads(marker.read_text())
    if capability != {'protocol': 1} or type(capability.get('protocol')) is not int:
        raise RuntimeError('Unsupported analytics capability manifest')
    entrypoint = source / 'services/analytics/server.ts'
    package = json.loads((source / 'package.json').read_text())
    if (entrypoint.is_symlink() or not entrypoint.is_file()
            or not package.get('dependencies', {}).get('@duckdb/node-api')):
        raise RuntimeError('Analytics capability is missing its runtime implementation')
    return True


def prepare_analytics(root):
    directory = root / 'analytics'
    if directory.is_symlink() or any(parent.is_symlink() for parent in directory.parents):
        raise RuntimeError('Analytics data directory must not use symbolic links')
    directory.mkdir(mode=0o700, exist_ok=True)
    if directory.stat().st_uid != os.getuid() or directory.stat().st_mode & 0o077:
        raise RuntimeError('Analytics data directory must be owned by the deploy user and private (0700)')
    # The service uses this host UID/GID. Probe only the analytics directory,
    # never change ownership or permissions on an existing runtime directory.
    probe = directory / ('.write-check-' + os.urandom(8).hex())
    fd = os.open(probe, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    os.close(fd)
    probe.unlink()
    path = root / 'secrets/analytics.env'
    if not path.exists():
        secret_rules.write_private(path, 'ANALYTICS_TOKEN=' + os.urandom(32).hex() + '\n')
    env = read_env(path)
    if set(env) != {'ANALYTICS_TOKEN'} or not re.fullmatch(r'[a-f0-9]{64}', env['ANALYTICS_TOKEN']):
        raise RuntimeError('Analytics environment must contain only its dedicated token')
    return 'ANALYTICS_TOKEN=' + env['ANALYTICS_TOKEN'] + '\n'


def editorial_jobs(source, env):
    """Expose a single runtime switch, never storage secrets, to the scheduler."""
    if env.get('DEPLOYMENT_ROLE') != 'primary' or env.get('EDITORIAL_JOBS_ENABLED', '1') != '1':
        return '0'
    for route in ('editorial', 'postcard-draft'):
        if not (source / 'src/app/api/cron' / route / 'route.ts').is_file():
            return '0'
    for purpose in ('MEDIA', 'BACKUP'):
        for key in ('BUCKET', 'REGION', 'ACCESS_KEY_ID', 'SECRET_ACCESS_KEY'):
            if not env.get(f'EDITORIAL_{purpose}_{key}', '').strip():
                return '0'
    return '1'


def prepare(root=ROOT, source=None, environ=None):
    environ = os.environ if environ is None else environ
    source = Path.cwd() if source is None else Path(source)
    sha = environ.get('TOOLBOX_RELEASE_SHA', '')
    if not re.fullmatch(r'[a-f0-9]{40}', sha) or (source / '.git').exists():
        raise RuntimeError('Build must use the verified Toolbox archive and full release SHA')
    env_path = root / 'secrets/app.env'
    if environ.get('TOOLBOX_RUNTIME_ENV') != str(env_path):
        raise RuntimeError('Unexpected runtime environment path')
    env = read_env(env_path)
    secret_rules.validate(env, require_runtime=True)
    digest = validate_activation(root, env)
    # Matches Toolbox's deploy reserve (Core::DiskMonitor::DEPLOY_FREE_BYTES).
    if shutil.disk_usage(root).free < DEPLOY_FREE_BYTES:
        raise RuntimeError('At least 10 GiB immediately free is required before release')
    scheduler = root / 'scheduler'
    scheduler.mkdir(mode=0o700, exist_ok=True)
    jobs = 'EDITORIAL_JOBS_ENABLED=' + editorial_jobs(source, env) + '\n'
    secret_rules.write_private(root / 'secrets/scheduler.env',
                               'DEPLOYMENT_ROLE=' + env['DEPLOYMENT_ROLE'] + '\nCRON_SECRET=' + env['CRON_SECRET'] + '\n' +
                               jobs)
    analytics_enabled = analytics_capable(source)
    analytics_env = prepare_analytics(root) if analytics_enabled else None
    contents = {name: (HERE / name).read_text() for name in ('compose.yml', 'nginx.conf', 'scheduler.py')}
    contents['editorial.env'] = jobs
    if analytics_enabled:
        contents['analytics.compose.yml'] = (HERE / 'analytics.compose.yml').read_text()
    public = {key: env[key] for key in PUBLIC_BUILD_KEYS if env.get(key)}
    identity = hashlib.sha256(json.dumps({'sha': sha, 'files': contents, 'public': public}, sort_keys=True).encode()).hexdigest()
    build_directory = root / 'builds' / identity
    build_directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    image_id_file = build_directory / 'image.id'
    log_path = root / 'deploy.log'
    if log_path.exists() and log_path.stat().st_size > 10 * 1024**2:
        for index in (2, 1):
            old = root / f'deploy.log.{index}'
            if old.exists(): old.replace(root / f'deploy.log.{index + 1}')
        log_path.replace(root / 'deploy.log.1')
    fd = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'a') as log:
        build = ['docker', 'build', '--iidfile', str(image_id_file), '--tag',
                 'bully-pulpit-production:' + identity[:20], '--label',
                 'org.opencontainers.image.revision=' + sha, '--build-arg',
                 'APP_URL=https://www.philipithomas.com']
        for key, value in public.items(): build += ['--build-arg', key + '=' + value]
        command(build + [str(source)], log=log)
        image_id = image_id_file.read_text().strip()
        if not re.fullmatch(r'sha256:[a-f0-9]{64}', image_id):
            raise RuntimeError('Build did not produce an immutable image ID')
        command(['docker', 'tag', image_id, 'bully-pulpit-production:' + sha[:12] + '-' + image_id[-12:]], log=log)
        # Preserve both application and Workflow state before additive migrations.
        command([sys.executable, str(HERE / 'database.py'), 'backup'], log=log)
    infra = root / 'releases' / (identity + '-' + image_id[-12:])
    release_env = '\n'.join([
        'BULLY_RUNTIME_DIR=' + str(root), 'BULLY_IMAGE=' + image_id,
        'BULLY_HOST_UID=' + str(os.getuid()), 'BULLY_HOST_GID=' + str(os.getgid()), ''])
    frozen = {**contents, 'release.env': release_env}
    if analytics_env is not None:
        frozen['analytics.env'] = analytics_env
    freeze_files(infra, frozen)
    paths = [str(infra / 'compose.yml'), str(infra / 'analytics.compose.yml')] if analytics_enabled else str(infra / 'compose.yml')
    required_services = ['app', 'proxy', 'scheduler'] + (['analytics'] if analytics_enabled else [])
    compose = {'name': 'bully-pulpit-production', 'x-toolbox-required-services': required_services, 'include': [{
        'path': paths, 'project_directory': str(infra),
        'env_file': str(infra / 'release.env'),
    }]}
    atomic_record(root / 'compose.json', compose)
    atomic_record(root / 'pending-deployment.json', {
        'application_sha': sha, 'image': image_id, 'infrastructure': str(infra),
        'compose': compose, 'copy_sha256': digest, 'role': env['DEPLOYMENT_ROLE'],
        'analytics_protocol': 1 if analytics_enabled else None,
        'prepared_at': datetime.datetime.now(datetime.timezone.utc).isoformat(),
    })
    print('Prepared immutable Bully Pulpit release; Compose will apply migrations and verify readiness')


def record(root=ROOT):
    pending = json.loads((root / 'pending-deployment.json').read_text())
    current = root / 'deployment.json'
    if current.exists(): atomic_record(root / 'previous-deployment.json', json.loads(current.read_text()))
    pending['ready_at'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
    atomic_record(current, pending)
    print('Recorded healthy Bully Pulpit deployment')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=('prepare', 'record', 'enable', 'activate'))
    parser.add_argument('--copy-sha256')
    args = parser.parse_args()
    if HERE.parent.parent != Path('/Users/philip/code/toolbox'):
        raise RuntimeError('Deployment commands must run from the production Toolbox checkout')
    if command(['git', 'status', '--porcelain'], cwd=HERE.parent.parent).strip():
        raise RuntimeError('Production Toolbox checkout must be clean')
    if command(['git', 'branch', '--show-current'], cwd=HERE.parent.parent).strip() != 'main':
        raise RuntimeError('Production Toolbox checkout must be on main')
    repository = HERE.parent.parent
    if command(['git', 'remote', 'get-url', 'origin'], cwd=repository).strip() != 'git@github.com:contraptionco/toolbox.git':
        raise RuntimeError('Unexpected production Toolbox remote')
    head = command(['git', 'rev-parse', 'HEAD'], cwd=repository).strip()
    remote = command(['git', 'ls-remote', '--exit-code', 'origin', 'refs/heads/main'], cwd=repository, timeout=120).split()
    if not remote or remote[0] != head:
        raise RuntimeError('Production Toolbox must match the current pushed main commit')
    with acquire_release_lock(ROOT):
        if args.operation == 'prepare': prepare()
        elif args.operation == 'record': record()
        else:
            digest = copy_identity(ROOT)
            if args.copy_sha256 != digest:
                raise RuntimeError('Supply the exact verified final source archive SHA256')
            marker = ROOT / ('enabled.json' if args.operation == 'enable' else 'primary.json')
            atomic_record(marker, {'copy_sha256': digest, 'created_at': datetime.datetime.now(datetime.timezone.utc).isoformat()})
            print('Recorded explicit deployment ' + args.operation + ' marker')


if __name__ == '__main__':
    try: main()
    except (RuntimeError, ValueError, KeyError, OSError, subprocess.SubprocessError):
        print('Deployment refused; check the verified release, private configuration and copy/activation records', file=sys.stderr)
        sys.exit(1)
