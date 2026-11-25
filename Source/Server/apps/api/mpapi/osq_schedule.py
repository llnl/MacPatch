"""
Queue name, task routing and beat schedule of the osquery inventory tasks.

Imports only celery, so conf/scripts/MPCeleryBeat.py can run the scheduler on a server that does
not have the API installed (the console server): beat only publishes task NAMES to Redis, the
workers on the API servers import and run the tasks.
"""
from celery.schedules import crontab

QUEUE = 'osq'
TASK_ROUTES = {'mpapi.osq.*': {'queue': QUEUE}}
BEAT_SCHEDULE = {
	'osq-sweep': {'task': 'mpapi.osq.sweep', 'schedule': 60.0},
	'osq-nightly': {'task': 'mpapi.osq.nightly', 'schedule': crontab(hour=3, minute=15)},
}
