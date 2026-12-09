"""
Settings edited in the Console (Admin -> Settings) override the same name in .mpglobal.

Values are in mp_settings. Each gunicorn worker re-reads the table at most every
SETTINGS_REFRESH_SECONDS (default 30), then copies the values into app.config, so the call
sites keep reading current_app.config[...] and none of them change. A database error keeps the
values already loaded, it never blocks a request.
"""
import time

from mpapi.mplogger import log_Error
from mpapi.server_settings import BY_NAME, normalize

REFRESH_SECONDS = 30
_next_refresh = 0.0


def _typed(setting, value):
	if setting['kind'] == 'bool':
		return value == 'yes'
	if setting['kind'] == 'int':
		return int(value)
	return value


def refresh(app, force=False):
	"""Copy the saved settings into app.config, at most every REFRESH_SECONDS."""
	global _next_refresh
	now = time.monotonic()
	if not force and now < _next_refresh:
		return
	# Set first so a failing database is retried on the next interval, not on every request
	_next_refresh = now + app.config.get('SETTINGS_REFRESH_SECONDS', REFRESH_SECONDS)

	from mpapi.app import db
	from mpapi.model import MpSettings
	try:
		rows = MpSettings.query.all()
		for row in rows:
			setting = BY_NAME.get(row.name)
			if setting is None:
				continue
			try:
				app.config[row.name] = _typed(setting, normalize(row.name, row.value))
			except ValueError as e:
				log_Error('[Settings] Ignoring saved value for %s: %s' % (row.name, e))
	except Exception as e:
		log_Error('[Settings] Unable to read mp_settings, keeping current values: %s' % e)
		try:
			db.session.rollback()
		except Exception:
			pass
