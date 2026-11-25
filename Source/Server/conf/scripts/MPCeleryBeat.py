#!/opt/MacPatch/Server/apps/env/console/bin/python3
"""
Celery beat for the MacPatch API tasks (osquery inventory). Run it on ONE server only; two beats
would queue every scheduled task twice. It runs from the console environment: it needs celery and
redis, not the API code, and only publishes task names to the shared Redis. The Celery workers on
the API servers (MPCeleryWorker) run the tasks.

Redis comes from REDIS_HOST / REDIS_PORT / REDIS_PASSWORD (.mpglobal, the same as the console's
sessions) or CELERY_BROKER_URL; REDIS_CELERY_DB (default 1) must match the API servers.
"""
import importlib.util
import os
import sys
from urllib.parse import quote

from celery import Celery
from dotenv import load_dotenv

APPS = os.environ.get('MP_APPS_DIR', '/opt/MacPatch/Server/apps')
# same files and order as the console (config.py), so REDIS_HOST resolves exactly as it does for its sessions
for name in ('.mpglobal', '.mpglobal_dev', '.mpconsole', '.mpconsole_dev'):
    load_dotenv(os.path.join(APPS, name), override=True)


def load_schedule():
    # the API's osq_schedule.py, loaded by path: it imports only celery
    path = os.path.join(APPS, 'api', 'mpapi', 'osq_schedule.py')
    spec = importlib.util.spec_from_file_location('osq_schedule', path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def broker_url():
    url = os.environ.get('CELERY_BROKER_URL')
    if url:
        return url
    host = os.environ.get('REDIS_HOST')
    if not host:
        sys.exit('No Celery broker: set REDIS_HOST (the shared Redis) or CELERY_BROKER_URL in .mpglobal or the environment.')
    pw = os.environ.get('REDIS_PASSWORD')
    return 'redis://%s%s:%d/%d' % ((':%s@' % quote(pw, safe='')) if pw else '', host,
                                   int(os.environ.get('REDIS_PORT') or '6379'), int(os.environ.get('REDIS_CELERY_DB') or '1'))


url = broker_url()          # checked first: a missing Redis host is the likelier mistake
sched = load_schedule()
app = Celery('mpapi')
app.conf.update(broker_url=url, task_ignore_result=True, task_routes=sched.TASK_ROUTES,
                broker_connection_retry_on_startup=True, beat_schedule=sched.BEAT_SCHEDULE)

if __name__ == '__main__':
    app.start(['beat', '--loglevel', 'info'] + sys.argv[1:])
