"""
AutoPKG software upload, API v2.

Same two steps as the patch upload in routes.py:

    POST /api/v2/autopkg/software/<token>                  create the software record, returns its suuid
    POST /api/v2/autopkg/software/upload/<suuid>/<token>   upload the package file (form field autoPKG) for that
                                                           record, and optionally its logo (form field autoPKGImage)

The record and the file end up the way the console's software wizard writes them (mp_software,
mp_software_criteria, file under SW_CONTENT_DIR/<suuid>, sw_size in KB, upper case MD5 in sw_hash).
"""
from flask import request, current_app
from flask_restful import reqparse
from werkzeug.utils import secure_filename
from datetime import datetime
import base64
import binascii
import hashlib
import os
import shutil
import sys
import uuid

from . import *
from mpapi.app import db, aws
from mpapi.mputil import *
from mpapi.model import *
from mpapi.mplogger import *

# JSON key -> mp_software column, the only columns a caller can set
TEXT_FIELDS = {
	'sName': 'sName', 'sVersion': 'sVersion', 'sVendor': 'sVendor', 'sDescription': 'sDescription',
	'sVendorURL': 'sVendorURL', 'patch_bundle_id': 'patch_bundle_id', 'sw_type': 'sw_type',
	'sw_app_path': 'sw_app_path', 'sw_env_var': 'sw_env_var',
}
INT_FIELDS = {'sReboot': 'sReboot', 'auto_patch': 'auto_patch'}
# Scripts are sent base64 encoded, like pkg_preinstall and pkg_postinstall for patches
SCRIPT_FIELDS = {
	'sw_pre_install_script': 'sw_pre_install_script', 'sw_post_install_script': 'sw_post_install_script',
	'sw_uninstall_script': 'sw_uninstall_script',
}
REQUIRED = ('sName', 'sVersion', 'sw_type', 'OSType', 'OSVersion')
# The only sw_type values this API takes, in the spelling the console stores (its dropdown matches on it).
# Agents compare the value case-insensitively, so a caller may send any case, it is stored as written here.
# The logo. It is served from /mp-content, so only raster images are taken (an SVG can carry scripts) and the content
# has to match the extension, the same check for every image.
IMAGE_FIELD = 'autoPKGImage'
IMAGE_MAX_BYTES = 5 * 1024 * 1024
IMAGE_SIGNATURES = {
	'.png': (b'\x89PNG\r\n\x1a\n',),
	'.jpg': (b'\xff\xd8\xff',), '.jpeg': (b'\xff\xd8\xff',),
	'.gif': (b'GIF87a', b'GIF89a'),
}
SW_TYPES = {t.lower(): t for t in ('package', 'packageZip', 'appDMG', 'packageDMG', 'appZip')}


def _auth(tag, token):
	"""Returns (user, None) or (None, (response, status))."""
	_user = verify_auth_token(token)
	if not _user or _user == "BadSignature" or _user == "SignatureExpired":
		log_Error('[%s]: Failed to verify token' % tag)
		return None, ({"result": '', "errorno": 100, "errormsg": 'Failed to verify token'}, 401)
	if not isValidAutoPKGUser(_user):
		log_Error('[%s]: User (%s) failed the autopkg authorization check.' % (tag, _user))
		return None, ({"result": '', "errorno": 101, "errormsg": 'Failed authorization check.'}, 403)
	return _user, None


def _is_uuid(value):
	try:
		uuid.UUID(str(value))
		return True
	except ValueError:
		return False


def _read_image(upload):
	"""Returns (file name, bytes, None), or (None, None, error message) when the upload is not an acceptable image."""
	name = secure_filename(upload.filename)
	ext = os.path.splitext(name)[1].lower()
	if ext not in IMAGE_SIGNATURES:
		return None, None, 'The image must be a %s file.' % ', '.join(sorted(IMAGE_SIGNATURES))
	data = upload.stream.read(IMAGE_MAX_BYTES + 1)
	if len(data) > IMAGE_MAX_BYTES:
		return None, None, 'The image is larger than %d MB.' % (IMAGE_MAX_BYTES // (1024 * 1024))
	if not data.startswith(IMAGE_SIGNATURES[ext]):
		return None, None, 'The image content does not match its %s extension.' % ext
	return name, data, None


def _md5_upper(path):
	md5 = hashlib.md5(usedforsecurity=False)
	with open(path, 'rb') as f:
		for chunk in iter(lambda: f.read(8192), b''):
			md5.update(chunk)
	return md5.hexdigest().upper()


class AddAutoPKGSoftware(MPResource):

	def __init__(self):
		self.reqparse = reqparse.RequestParser()
		super(AddAutoPKGSoftware, self).__init__()

	def post(self, token):
		try:
			_user, err = _auth('AddAutoPKGSoftware][POST', token)
			if err:
				return err

			_jdata = request.get_json(silent=True) or {}
			_body = _jdata.get('autoPKGData')
			if not isinstance(_body, dict):
				return {"result": '', "errorno": 102, "errormsg": 'Missing autoPKGData object.'}, 400

			_missing = [k for k in REQUIRED if not str(_body.get(k) or '').strip()]
			if _missing:
				return {"result": '', "errorno": 102, "errormsg": 'Missing required field(s): %s' % ', '.join(_missing)}, 400

			_sw_type = SW_TYPES.get(str(_body.get('sw_type') or '').strip().lower())
			if _sw_type is None:
				return {"result": '', "errorno": 102, "errormsg": 'sw_type is required and must be one of: %s' % ', '.join(SW_TYPES.values())}, 400

			if MpSoftware.query.filter(MpSoftware.sName == _body['sName'], MpSoftware.sVersion == _body['sVersion']).first() is not None:
				return {"result": '', "errorno": 9003, "errormsg": 'Software already exists.'}, 409

			_suuid = str(uuid.uuid4())
			_sw = MpSoftware()
			setattr(_sw, 'suuid', _suuid)
			setattr(_sw, 'cdate', datetime.now())
			setattr(_sw, 'mdate', datetime.now())

			for key, col in TEXT_FIELDS.items():
				if key in _body and _body[key] is not None:
					setattr(_sw, col, str(_body[key]))
			setattr(_sw, 'sw_type', _sw_type)

			for key, col in INT_FIELDS.items():
				if key in _body and _body[key] is not None:
					try:
						setattr(_sw, col, int(_body[key]))
					except (TypeError, ValueError):
						return {"result": '', "errorno": 102, "errormsg": '%s must be a number.' % key}, 400

			for key, col in SCRIPT_FIELDS.items():
				if _body.get(key):
					try:
						setattr(_sw, col, base64.b64decode(_body[key], validate=True).decode('utf-8'))
					except (binascii.Error, ValueError):
						return {"result": '', "errorno": 102, "errormsg": '%s must be base64 encoded text.' % key}, 400

			# The state is not taken from the caller. Every record starts in Create (0) and is promoted in the console,
			# so nothing reaches agents until someone has looked at it. A sState in the body is ignored.
			setattr(_sw, 'sState', 0)
			# The package is uploaded next, until then there is no file
			setattr(_sw, 'sw_useS3', 1 if current_app.config['AWS_S3_BUCKET_AS_DEFAULT'] else 0)
			db.session.add(_sw)

			for order, (ctype, cdata) in enumerate((('OSType', _body['OSType']), ('OSVersion', _body['OSVersion']),
													('OSArch', _body.get('OSArch') or 'X86')), start=1):
				_crit = MpSoftwareCriteria()
				setattr(_crit, 'suuid', _suuid)
				setattr(_crit, 'type', ctype)
				setattr(_crit, 'type_data', str(cdata))
				setattr(_crit, 'type_order', order)
				db.session.add(_crit)

			db.session.commit()
			self.AddUploadRequest(_user, _suuid)
			log_Info('[AddAutoPKGSoftware][POST]: User (%s) created software %s %s (%s).' % (_user, _body['sName'], _body['sVersion'], _suuid))

			linebk = "-----------------------------------------------"
			sendEmailMessage("New AutoPKG Software Created", "\r\n".join(
				["User: " + _user, linebk, "SoftwareID: " + _suuid, "Name: " + str(_body['sName']), "Version: " + str(_body['sVersion'])]))

			return {"result": _suuid, "errorno": 0, "errormsg": ''}, 201

		except Exception as e:
			db.session.rollback()
			exc_type, exc_obj, exc_tb = sys.exc_info()
			message = str(e.args[0] if e.args else e)
			log_Error('[AddAutoPKGSoftware][POST][Exception][Line: {}] Message: {}'.format(exc_tb.tb_lineno, message))
			return {'errorno': 500, 'errormsg': message, 'result': {}}, 500

	def AddUploadRequest(self, user, suuid):
		_req = MpUploadRequest()
		setattr(_req, 'requestid', suuid)
		setattr(_req, 'uid', user)
		setattr(_req, 'cdate', datetime.now())
		setattr(_req, 'enabled', '1')
		db.session.add(_req)
		db.session.commit()


class UploadAutoPKGSoftware(MPResource):

	def __init__(self):
		self.reqparse = reqparse.RequestParser()
		super(UploadAutoPKGSoftware, self).__init__()

	def post(self, suuid, token):
		try:
			_user, err = _auth('UploadAutoPKGSoftware][POST', token)
			if err:
				return err

			# suuid builds file system paths, it has to be a UUID
			if not _is_uuid(suuid):
				return {"result": '', "errorno": 400, "errormsg": 'Invalid software id.'}, 400

			_file = request.files.get('autoPKG')
			if _file is None or not _file.filename:
				return {"result": '', "errorno": 103, "errormsg": 'No file was uploaded (form field autoPKG).'}, 400
			filename = secure_filename(_file.filename)
			if len(filename) < 5:
				return {"result": '', "errorno": 103, "errormsg": 'Invalid file name.'}, 400

			# The logo is optional. It is checked here, with the package name, so a bad one stops the request
			# before anything is saved and the caller can send both again.
			img_name = img_data = None
			_img = request.files.get(IMAGE_FIELD)
			if _img is not None and _img.filename:
				img_name, img_data, img_err = _read_image(_img)
				if img_err:
					return {"result": '', "errorno": 106, "errormsg": img_err}, 400
				if img_name == filename:
					return {"result": '', "errorno": 106, "errormsg": 'The image and the package can not have the same file name.'}, 400

			sw = MpSoftware.query.filter_by(suuid=suuid).first()
			if sw is None:
				log_Error('[UploadAutoPKGSoftware][POST]: Software (%s) was not found to update.' % suuid)
				return {"result": '', "errorno": 104, "errormsg": 'Software not found.'}, 404

			# Only a record this API created and that has no file yet takes an upload, so this call
			# can not replace the package of software that agents already install
			if sw.sw_url:
				return {"result": '', "errorno": 9004, "errormsg": 'Software already has a package.'}, 409
			if MpUploadRequest.query.filter_by(requestid=suuid, enabled=1).first() is None:
				return {"result": '', "errorno": 105, "errormsg": 'No open upload request for this software.'}, 403

			use_s3 = 1 if current_app.config['AWS_S3_BUCKET_AS_DEFAULT'] else 0
			file_url = os.path.join('/sw', suuid, filename)

			if use_s3:
				tmp_dir = os.path.join('/tmp/sw', suuid)
				os.makedirs(tmp_dir, exist_ok=True)
				file_path = os.path.join(tmp_dir, filename)
				_file.save(file_path)
				try:
					size_kb, file_hash = os.path.getsize(file_path) / 1000, _md5_upper(file_path)
					aws.uploadFileToS3(file_path, file_url)
				finally:
					shutil.rmtree(tmp_dir, ignore_errors=True)
			else:
				upload_dir = os.path.join(current_app.config['SW_CONTENT_DIR'], suuid)
				os.makedirs(upload_dir, exist_ok=True)
				file_path = os.path.join(upload_dir, filename)
				_file.save(file_path)
				size_kb, file_hash = os.path.getsize(file_path) / 1000, _md5_upper(file_path)

			# Like the console, the logo is always kept on the server's disk, also when the package goes to S3
			if img_data is not None:
				img_dir = os.path.join(current_app.config['SW_CONTENT_DIR'], suuid)
				os.makedirs(img_dir, exist_ok=True)
				with open(os.path.join(img_dir, img_name), 'wb') as f:
					f.write(img_data)
				sw.sw_img_path = os.path.join('/sw', suuid, img_name)

			sw.sw_path   = file_path
			sw.sw_url    = file_url
			sw.sw_size   = int(size_kb)
			sw.sw_hash   = file_hash
			sw.sw_useS3  = use_s3
			sw.mdate     = datetime.now()

			# The upload closes the request that AddAutoPKGSoftware opened
			for r in MpUploadRequest.query.filter_by(requestid=suuid, enabled=1).all():
				r.enabled = 0

			db.session.commit()
			log_Info('[UploadAutoPKGSoftware][POST]: User (%s) uploaded %s%s for software %s.' % (_user, filename, ' and logo ' + img_name if img_name else '', suuid))
			return {"result": '', "errorno": 0, "errormsg": ""}, 202

		except Exception as e:
			db.session.rollback()
			exc_type, exc_obj, exc_tb = sys.exc_info()
			message = str(e.args[0] if e.args else e)
			log_Error('[UploadAutoPKGSoftware][POST][Exception][Line: {}] Message: {}'.format(exc_tb.tb_lineno, message))
			return {'errorno': 500, 'errormsg': message, 'result': {}}, 500
