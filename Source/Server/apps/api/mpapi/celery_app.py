"""
Celery for the API. Start a worker from the api directory (on every API server):

    celery -A mpapi.celery_app:celery worker -l info -Q osq

The scheduler runs on ONE server, the console server: conf/scripts/MPCeleryBeat.py (it does not
need the API code, see osq_schedule.py).

Tasks run inside a Flask app context, so they use the same config and database as the API.
Broker: CELERY_BROKER_URL (default redis://localhost:6379/0).
"""
from celery import Celery, Task
from mpapi.osq_schedule import BEAT_SCHEDULE, TASK_ROUTES

celery = Celery('mpapi')
_app = None


def flask_app():
	global _app
	if _app is None:
		from mpapi.app import create_app
		_app = create_app()
	return _app


class ContextTask(Task):
	def __call__(self, *args, **kwargs):
		with flask_app().app_context():
			return self.run(*args, **kwargs)


class BrokerNotConfigured(RuntimeError):
	pass


def _configure(cfg):
	"""cfg is a Flask config or the Config class; both support .get()-style access through getattr below."""
	get = (lambda k, d=None: cfg.get(k, d)) if hasattr(cfg, 'get') else (lambda k, d=None: getattr(cfg, k, d))
	if not get('CELERY_BROKER_URL'):
		raise BrokerNotConfigured('No Celery broker: set REDIS_HOST (the shared Redis, as the console uses) '
								  'or CELERY_BROKER_URL in .mpglobal or the environment.')
	celery.conf.update(
		broker_url=get('CELERY_BROKER_URL'),
		task_always_eager=get('CELERY_TASK_ALWAYS_EAGER', False),
		task_ignore_result=True,
		task_routes=TASK_ROUTES,
		broker_connection_retry_on_startup=True,
		beat_schedule=BEAT_SCHEDULE)


def init_celery(app):
	"""Configure the shared Celery object from the Flask config (called by create_app)."""
	global _app
	_app = app
	_configure(app.config)
	return celery


# The celery CLI (worker, beat) imports this module without creating the Flask app, so configure
# from the Config class right away; create_app() repeats it with the final Flask config.
from mpapi.config import Config
_configure(Config)

celery.Task = ContextTask


@celery.task(name='mpapi.osq.apply_client', base=ContextTask)
def apply_client(client_id):
	"""Apply the staged results of one client (queued by the /results route)."""
	from mpapi.shared import osq_service as svc
	while svc.process_staging(client_id=client_id) >= svc.BATCH:
		pass


@celery.task(name='mpapi.osq.sweep', base=ContextTask)
def sweep():
	"""Safety net: apply anything left in staging (broker was down, a task was lost) and purge removed queries."""
	from mpapi.shared import osq_service as svc
	while svc.process_staging() >= svc.BATCH:
		pass
	svc.purge_removed_queries()


@celery.task(name='mpapi.osq.nightly', base=ContextTask)
def nightly(history_days=90, staging_days=7):
	from mpapi.shared import osq_service as svc
	return svc.purge_retention(history_days, staging_days)


def enqueue_client(client_id):
	"""Queue apply_client. Never raises: the result is already in inv_staging and sweep() will pick it up."""
	try:
		apply_client.apply_async(args=[client_id], retry=False, ignore_result=True)
		return True
	except Exception as e:
		from mpapi.mplogger import log_Warn
		log_Warn('[osq] could not queue task for %s (%s); the sweep will apply it' % (client_id, e))
		return False
