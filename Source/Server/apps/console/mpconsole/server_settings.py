"""
Server settings that can be edited in Admin -> Settings.

The values are stored in mp_settings and override the same name in .mpglobal. Only the names
listed here are accepted, so the page can never write a secret (SECRET_KEY, DB_PASS, ...) or an
unknown name. To move another .mpglobal setting to the page, add it to SETTINGS.

The API keeps its own copy of this file (mpapi/server_settings.py), keep the two in step.

kind: bool ('yes'/'no'), int (min/max), text
"""

SETTINGS = [
	# Agent connection, the API reads these on every request
	{'name': 'VERIFY_CLIENTID', 'group': 'Agent Connection', 'kind': 'bool', 'default': 'no',
	 'label': 'Verify client ID',
	 'help': 'Check the client ID is a registered client before processing a request.'},
	{'name': 'REQUIRE_SIGNATURES', 'group': 'Agent Connection', 'kind': 'bool', 'default': 'no',
	 'label': 'Require request signatures',
	 'help': 'Verify the client signature on API requests. The client must be registered.'},
	{'name': 'ALLOW_MIXED_SIGNATURES', 'group': 'Agent Connection', 'kind': 'bool', 'default': 'yes',
	 'label': 'Allow mixed signatures',
	 'help': 'Accept requests with a bad signature (for a rollout). Turn off once every client signs.'},
	{'name': 'CLIENTID_ZERO', 'group': 'Agent Connection', 'kind': 'bool', 'default': 'yes',
	 'label': 'Allow client ID zero',
	 'help': 'Accept the all-zero client ID some tools use before a client has an ID.'},
	{'name': 'POST_CHECKIN_TO_SYSLOG', 'group': 'Agent Connection', 'kind': 'bool', 'default': 'no',
	 'label': 'Post check-ins to syslog',
	 'help': 'Write each client check-in to syslog (for Splunk).'},
]

BY_NAME = {s['name']: s for s in SETTINGS}


def isBool(value):
	return str(value).strip().lower() in ('yes', 'no')


def normalize(name, value):
	"""
	The value to store for a setting, or raises ValueError with a message for the page.
	Unknown names are rejected.
	"""
	setting = BY_NAME.get(name)
	if setting is None:
		raise ValueError('Unknown setting: %s' % name)

	value = '' if value is None else str(value).strip()
	kind = setting['kind']

	if kind == 'bool':
		value = value.lower()
		if value not in ('yes', 'no'):
			raise ValueError('%s must be yes or no.' % setting['label'])
		return value

	if kind == 'int':
		try:
			number = int(value)
		except ValueError:
			raise ValueError('%s must be a number.' % setting['label'])
		if number < setting.get('min', number) or number > setting.get('max', number):
			raise ValueError('%s must be between %s and %s.' % (setting['label'], setting.get('min'), setting.get('max')))
		return str(number)

	if len(value) > 1000:
		raise ValueError('%s is too long.' % setting['label'])
	return value
