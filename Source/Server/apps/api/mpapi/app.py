import os
import logging, logging.handlers
from flask.logging import default_handler
import json
import subprocess
import sys

from flask import Flask, request, abort
from datetime import datetime, date
from packaging import version

from mpapi.config import Config
from mpapi.extensions import db, migrate, cache, aws
from mpapi import dbtls

def create_app(config_object=Config):

	app = Flask(__name__)
	
	# Read-in Config Data
	app.config.from_object(config_object)
	setup_logging(app)

	# Add teardown_request to the app, here we ensure the db session is removed after the
	# request has been completed in any way.
	# db.session.remove will call rollback explicitly if needed
	@app.teardown_request
	def shutdown_session(exception):
		if not exception:
			db.session.commit()

		db.session.remove()

	@app.teardown_appcontext
	def teardown_appcontext(response_or_exc):
		db.session.remove()

	app.config.from_object(config_object)
	app.config['JSON_SORT_KEYS'] = False

	# Configure SQLALCHEMY_DATABASE_URI for MySQL
	_uriBase = f"mysql+pymysql://{app.config['DB_USER']}:{app.config['DB_PASS']}@{app.config['DB_HOST']}:{app.config['DB_PORT']}"
	_uriFull = f"{_uriBase}/{app.config['DB_NAME']}"
	app.config['SQLALCHEMY_DATABASE_URI'] = _uriFull
	app.config['DB_URI_STRING'] = _uriBase

	# This config option will convert all date objects to string
	app.config['RESTFUL_JSON'] = {'default': json_serial}

	
	register_extensions(app)
	from mpapi.celery_app import init_celery
	init_celery(app)
	register_blueprints(app)

	@app.before_request
	def refresh_saved_settings():
		# Settings saved in the Console override .mpglobal, see settings_overlay.py
		from mpapi import settings_overlay
		settings_overlay.refresh(app)

	@app.before_request
	def only_supported_agents():
		req = request.environ
		pathInfo = req['PATH_INFO']
		for allowPath in app.config['BEFORE_REQUEST']:
			if allowPath in pathInfo:
				app.logger.info("Bypass before_request for " + pathInfo)
				break
			else:
				_req_agent_ver = '0'
				if 'HTTP_X_AGENT_VER' in req:
					_req_agent_ver = req['HTTP_X_AGENT_VER']

				# Agent Ver is Less than Min Agent Ver
				if app.config['VERIFY_MIN_AGENT_VER']:
					if version.parse(_req_agent_ver) < version.parse(str(app.config['MIN_AGENT_VER'])):
						abort(409)
						#return {'errorno': 409, 'errormsg': 'Agent Version not accepted.', 'result': {}}, 409
					else:
						break

	return app

def register_extensions(app):
	# One shared TLS context for the MySQL connections, see dbtls.py
	dbtls.install()
	db.init_app(app)
	migrate.init_app(app, db)
	# Flask-Caching 2.5+ uses 'SimpleCache' instead of 'simple'
	cache.init_app(app, config={'CACHE_TYPE': 'SimpleCache'})
	aws.init_app(app)

def register_blueprints(app):

	if app.config['ALLOW_CONTENT_DOWNLOAD']:
		# If Debug, allow file download, else prod use NGINX
		# for file downloads
		from .main import main as bp_main
		app.register_blueprint(bp_main, url_prefix='/mp-content')

	from .agent import agent as bp_agent
	app.register_blueprint(bp_agent, url_prefix=app.config['URL_PREFIX'])

	from .agent_2 import agent_2 as bp_agent_2
	app.register_blueprint(bp_agent_2, url_prefix='/api/v2')

	from .agent_3 import agent_3 as bp_agent_3
	app.register_blueprint(bp_agent_3, url_prefix='/api/v3')

	from .auth import auth as bp_auth
	app.register_blueprint(bp_auth, url_prefix=app.config['URL_PREFIX'])

	from .autopkg import autopkg as bp_autopkg
	app.register_blueprint(bp_autopkg, url_prefix=app.config['URL_PREFIX'])

	from .autopkg_2 import autopkg_2 as bp_autopkg_2
	app.register_blueprint(bp_autopkg_2, url_prefix='/api/v2')

	from .aws import aws as bp_aws
	app.register_blueprint(bp_aws, url_prefix=app.config['URL_PREFIX'])

	from .checkin import checkin as bp_checkin
	app.register_blueprint(bp_checkin, url_prefix=app.config['URL_PREFIX'])

	from .checkin_2 import checkin_2 as bp_checkin_2
	app.register_blueprint(bp_checkin_2, url_prefix='/api/v2')
 
	from .checkin_3 import checkin_3 as bp_checkin_3
	app.register_blueprint(bp_checkin_3, url_prefix='/api/v3')

	from .inventory import inventory as bp_inventory
	app.register_blueprint(bp_inventory, url_prefix=app.config['URL_PREFIX'])

	from .inventory_2 import inventory_2 as bp_inventory_2
	app.register_blueprint(bp_inventory_2, url_prefix='/api/v2')

	from .inventory_3 import inventory_3 as bp_inventory_3
	app.register_blueprint(bp_inventory_3, url_prefix='/api/v3')

	from .mac_profiles import mac_profiles as bp_mac_profiles
	app.register_blueprint(bp_mac_profiles, url_prefix=app.config['URL_PREFIX'])

	from .mac_profiles_2 import mac_profiles_2 as bp_mac_profiles_2
	app.register_blueprint(bp_mac_profiles_2, url_prefix='/api/v2')

	from .patches import patches as bp_patches
	app.register_blueprint(bp_patches, url_prefix=app.config['URL_PREFIX'])

	from .patches_2 import patches_2 as bp_patches_2
	app.register_blueprint(bp_patches_2, url_prefix='/api/v2')

	from .patches_3 import patches_3 as bp_patches_3
	app.register_blueprint(bp_patches_3, url_prefix='/api/v3')

	from .patches_4 import patches_4 as bp_patches_4
	app.register_blueprint(bp_patches_4, url_prefix='/api/v4')

	from .provisioning import provisioning as bp_provisioning
	app.register_blueprint(bp_provisioning, url_prefix=app.config['URL_PREFIX'])

	from .register import register as bp_register
	app.register_blueprint(bp_register, url_prefix=app.config['URL_PREFIX'])

	from .register_2 import register_2 as bp_register_2
	app.register_blueprint(bp_register_2, url_prefix='/api/v2')

	from .servers import servers as bp_servers
	app.register_blueprint(bp_servers, url_prefix=app.config['URL_PREFIX'])

	from .servers_2 import servers_2 as bp_servers_2
	app.register_blueprint(bp_servers_2, url_prefix='/api/v2')

	from .software import software as bp_software
	app.register_blueprint(bp_software, url_prefix=app.config['URL_PREFIX'])

	from .software_2 import software_2 as bp_software_2
	app.register_blueprint(bp_software_2, url_prefix='/api/v2')

	from .software_3 import software_3 as bp_software_3
	app.register_blueprint(bp_software_3, url_prefix='/api/v3')

	from .software_4 import software_4 as bp_software_4
	app.register_blueprint(bp_software_4, url_prefix='/api/v4')

	from .srv_utils import srv as bp_srv_utils
	app.register_blueprint(bp_srv_utils, url_prefix=app.config['URL_PREFIX'])

	from .status import status as bp_status
	app.register_blueprint(bp_status, url_prefix=app.config['URL_PREFIX'])

	from .support import support as bp_support
	app.register_blueprint(bp_support, url_prefix=app.config['URL_PREFIX'])

	# /api/v5: single API baseline for MacPatch 4.4.0+ clients. The versioned blueprints above
	# can be removed once their support window ends.
	from .agent_5 import agent_5 as bp_agent_5
	app.register_blueprint(bp_agent_5, url_prefix='/api/v5')
	from .aws_5 import aws_5 as bp_aws_5
	app.register_blueprint(bp_aws_5, url_prefix='/api/v5')
	from .checkin_5 import checkin_5 as bp_checkin_5
	app.register_blueprint(bp_checkin_5, url_prefix='/api/v5')
	from .inventory_5 import inventory_5 as bp_inventory_5
	app.register_blueprint(bp_inventory_5, url_prefix='/api/v5')
	from .patches_5 import patches_5 as bp_patches_5
	app.register_blueprint(bp_patches_5, url_prefix='/api/v5')
	from .provisioning_5 import provisioning_5 as bp_provisioning_5
	app.register_blueprint(bp_provisioning_5, url_prefix='/api/v5')
	from .register_5 import register_5 as bp_register_5
	app.register_blueprint(bp_register_5, url_prefix='/api/v5')
	from .software_5 import software_5 as bp_software_5
	app.register_blueprint(bp_software_5, url_prefix='/api/v5')
	from .status_5 import status_5 as bp_status_5
	app.register_blueprint(bp_status_5, url_prefix='/api/v5')

	# /api/v6: the next baseline. The same routes as /api/v5 (kept as separate *_6 packages so v6 can
	# grow on its own), every response is signed, see shared/response_signing.py. Once all agents use
	# /api/v6 the older blueprints above can be removed.
	from .agent_6 import agent_6 as bp_agent_6
	app.register_blueprint(bp_agent_6, url_prefix='/api/v6')
	from .aws_6 import aws_6 as bp_aws_6
	app.register_blueprint(bp_aws_6, url_prefix='/api/v6')
	from .checkin_6 import checkin_6 as bp_checkin_6
	app.register_blueprint(bp_checkin_6, url_prefix='/api/v6')
	from .inventory_6 import inventory_6 as bp_inventory_6
	app.register_blueprint(bp_inventory_6, url_prefix='/api/v6')
	from .patches_6 import patches_6 as bp_patches_6
	app.register_blueprint(bp_patches_6, url_prefix='/api/v6')
	from .provisioning_6 import provisioning_6 as bp_provisioning_6
	app.register_blueprint(bp_provisioning_6, url_prefix='/api/v6')
	from .register_6 import register_6 as bp_register_6
	app.register_blueprint(bp_register_6, url_prefix='/api/v6')
	from .software_6 import software_6 as bp_software_6
	app.register_blueprint(bp_software_6, url_prefix='/api/v6')
	from .status_6 import status_6 as bp_status_6
	app.register_blueprint(bp_status_6, url_prefix='/api/v6')

	from .shared import response_signing
	response_signing.init_app(app)

class OwnedWatchedFileHandler(logging.handlers.WatchedFileHandler):
	'''
	WatchedFileHandler re-opens the log file once it has been rotated (renamed) by
	logrotate (Linux) or newsyslog (macOS), it is safe to use from every gunicorn worker.
	The log is not rotated in-process, every worker process would rotate the same file.

	When running as root (gunicorn master with preload_app), a file it creates is given
	to the owner of the log directory, so the workers can still open it after a rotation.
	'''
	def _open(self):
		stream = super()._open()
		if os.geteuid() == 0:
			try:
				_dir = os.stat(os.path.dirname(self.baseFilename))
				os.chown(self.baseFilename, _dir.st_uid, _dir.st_gid)
			except OSError:
				pass
		return stream

def setup_logging(app):
	_level = getattr(logging, app.config['LOGGING_LEVEL'].upper(), logging.INFO)
	app.logger.setLevel(_level if isinstance(_level, int) else logging.INFO)

	# Flask adds a stderr handler by default, under gunicorn that duplicates every
	# line into stderr (journald / launchd stderr file, which is not rotated)
	app.logger.removeHandler(default_handler)

	# create_app can be called more than once in a process, do not add duplicate handlers
	for _handler in [h for h in app.logger.handlers if getattr(h, '_macpatch', False)]:
		app.logger.removeHandler(_handler)
		_handler.close()

	formatter = logging.Formatter(app.config['LOGGING_FORMAT'])
	handlers = [OwnedWatchedFileHandler(app.config['LOG_FILE'])]
	if app.debug:
		handlers.append(logging.StreamHandler(sys.stdout))

	for _handler in handlers:
		_handler._macpatch = True
		_handler.setFormatter(formatter)
		app.logger.addHandler(_handler)

def json_serial(obj):
	"""JSON serializer for objects not serializable by default json code"""

	if isinstance(obj, (date, datetime)):
		serial = obj.isoformat()
		return serial
