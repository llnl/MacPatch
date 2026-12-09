"""Admin -> Settings: server settings that used to be edited in .mpglobal, and the site keys."""
from datetime import datetime

from flask import render_template, request, jsonify

from . import settings
from mpconsole.app import db
from mpconsole.model import MpSettings
from mpconsole.modes import adminRole, localAdmin
from mpconsole.mplogger import log_Error, log_Info
from mpconsole.app_decorators import login_required
from mpconsole.mpsetupdb import rotateSiteKeys, siteKeyStatus
from mpconsole import server_settings


def _isAdmin():
	return localAdmin() or adminRole()


def _saved():
	return {row.name: row.value for row in MpSettings.query.all()}


@settings.route('/')
@login_required
def index():
	if not _isAdmin():
		return 'Administrator access is required.', 403

	saved = _saved()
	groups = {}
	for s in server_settings.SETTINGS:
		item = dict(s)
		item['value'] = saved.get(s['name'], s['default'])
		item['saved'] = s['name'] in saved
		groups.setdefault(s['group'], []).append(item)

	return render_template('admin/settings.html', groups=groups, site_keys=siteKeyStatus())


@settings.route('/save', methods=['POST'])
@login_required
def save():
	if not _isAdmin():
		return jsonify(errormsg='Administrator access is required.'), 403

	body = request.get_json(silent=True) or {}
	values = body.get('settings')
	if not isinstance(values, dict) or not values:
		return jsonify(errormsg='No settings were sent.'), 400

	# Validate everything first, nothing is saved unless every value is good
	clean = {}
	try:
		for name, value in values.items():
			clean[name] = server_settings.normalize(name, value)
	except ValueError as e:
		return jsonify(errormsg=str(e)), 400

	try:
		saved = {row.name: row for row in MpSettings.query.filter(MpSettings.name.in_(list(clean))).all()}
		for name, value in clean.items():
			row = saved.get(name)
			if row is None:
				db.session.add(MpSettings(name=name, value=value, mdate=datetime.now()))
			elif row.value != value:
				row.value = value
				row.mdate = datetime.now()
		db.session.commit()
	except Exception as e:
		db.session.rollback()
		log_Error('[Settings][save] %s' % e)
		return jsonify(errormsg='Unable to save the settings.'), 500

	return jsonify(errormsg='', result={'saved': len(clean),
										'note': 'API servers pick up changes within about 30 seconds.'})


@settings.route('/site_keys/rotate', methods=['POST'])
@login_required
def rotateKeys():
	if not _isAdmin():
		return jsonify(errormsg='Administrator access is required.'), 403

	# A rotation affects every agent, make the request say so on purpose
	body = request.get_json(silent=True) or {}
	if body.get('confirm') != 'ROTATE':
		return jsonify(errormsg='Type ROTATE to confirm.'), 400

	key, error = rotateSiteKeys()
	if error:
		log_Error('[Settings][rotateKeys] %s' % error)
		return jsonify(errormsg=error), 500

	log_Info('[Settings][rotateKeys] New site key active (%s).' % key.pubKeyHash)
	return jsonify(errormsg='', result={'hash': key.pubKeyHash, 'keys': siteKeyStatus()})
