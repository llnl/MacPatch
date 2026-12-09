'''
	Default data for new MacPatch installs

	Used by the flask CLI commands in cli.py, all functions require an application context.
'''
import uuid
import hashlib
import os.path
from datetime import datetime
from flask import current_app
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from sqlalchemy import inspect, text
from sqlalchemy.exc import SQLAlchemyError

from mpconsole.app import db
from mpconsole.mputil import read_config_file
from mpconsole.model import MpClientsRegistrationSettings, MpSiteKeys
from mpconsole.model import AgentConfig, AgentConfigData
from mpconsole.model import MpPatchGroup, PatchGroupMembers
from mpconsole.model import MpAsusCatalogList
from mpconsole.model import MpServer, MpServerList
from mpconsole.model import MpSoftwareGroup, MpSoftwareGroupPrivs
from mpconsole.model import MpClientGroups, MpClient, MpClientGroupMembers, MpClientTasks
from mpconsole.model import MpClientSettings

basedir = os.path.abspath(os.path.dirname(__file__))

""" 
	Global Methods
"""
def checkDatabase():
	"""
	Verify the database is reachable and the schema has been created.
	Returns (ok: bool, message: str)
	"""
	try:
		db.session.execute(text("SELECT 1"))
	except SQLAlchemyError as e:
		return False, f"Unable to connect to the database: {e.__class__.__name__}: {e}"

	missing = [t for t in ('alembic_version', 'mp_adm_users', 'mp_adm_users_info') if not inspect(db.engine).has_table(t)]
	if missing:
		return False, "Database schema has not been created, missing table(s): " + ", ".join(missing)

	return True, "Database is ready."

def addDefaultData(owner):
	"""Add the default data for a new install, owner is the admin user_id that owns the default groups"""
	addRegConfig()
	addSiteKeys()
	addClientConfig()
	addDefaultPatchGroup(owner)
	addDefaultSWGroup(owner)
	addDefaultSUSGroup()
	addDefaultServerList()
	addDefaultServerConfig()
	addDefaultClientGroup(owner)
	addDefaultTasksToClientGroup()
	addDefaultSettingsClientGroup()

# Agent Registration Settings ------------------------------------------------
def hasRegConfig():
	res = MpClientsRegistrationSettings.query.all()
	if res is not None and len(res) >= 1:
		return True
	else:
		return False
	
def addRegConfig():
	# Check for config
	print("- Adding Client Registration Settings")
	if hasRegConfig():
		print("\t! Client Registration Settings already exist")
		return False

	# Add Agent Config
	db.session.add(MpClientsRegistrationSettings(autoreg="0", autoreg_key="999999999", client_parking="0"))
	db.session.commit()
	print("\t* Client Registration Settings Added")
	
# Add Site Keys  -------------------------------------------------------------
def hasSiteKeys():
	_siteData = getSiteKeyData()
	res = MpSiteKeys.query.filter(MpSiteKeys.pubKeyHash==_siteData['pubKeyHash'],
								MpSiteKeys.priKeyHash==_siteData['priKeyHash'],
								MpSiteKeys.active==1).first()
	if res is not None:
		return True
	else:
		return False

def addSiteKeys():
	# Check for config
	print("- Adding Site Keys")
	if hasSiteKeys():
		print("\t! Site Keys already exist")
		return False

	_siteData = getSiteKeyData()

	# Add Site Keys
	db.session.add(MpSiteKeys(pubKey=_siteData['pubKey'], pubKeyHash=_siteData['pubKeyHash'],
							priKey=_siteData['priKey'], priKeyHash=_siteData['priKeyHash'],
							active="1", mdate=datetime.now()))
	db.session.commit()
	print("\t* Site Keys Added")

def resetSiteKeys():
	# Check for config
	if hasSiteKeys():
		return False

	_siteData = getSiteKeyData()

	res = MpSiteKeys.query.filter(MpSiteKeys.active == 1).first()
	if res is not None:
		setattr(res, 'active', 2)
		setattr(res, 'request_new_key', 1)
		db.session.commit()

	# Add Site Keys
	db.session.add(MpSiteKeys(pubKey=_siteData['pubKey'], pubKeyHash=_siteData['pubKeyHash'],
							priKey=_siteData['priKey'], priKeyHash=_siteData['priKeyHash'],
							active="1", mdate=datetime.now()))
	db.session.commit()

def siteKeyPair(bits=4096):
	"""A new RSA key pair as PEM strings (private, public), same format ServerSetup writes."""
	key = rsa.generate_private_key(public_exponent=65537, key_size=bits)
	private_pem = key.private_bytes(encoding=serialization.Encoding.PEM,
									format=serialization.PrivateFormat.TraditionalOpenSSL,
									encryption_algorithm=serialization.NoEncryption()).decode('utf-8')
	public_pem = key.public_key().public_bytes(encoding=serialization.Encoding.PEM,
											   format=serialization.PublicFormat.SubjectPublicKeyInfo).decode('utf-8')
	return private_pem, public_pem

def rotateSiteKeys(bits=4096):
	"""
	Replace the active site key with a newly generated one, no key files are involved.

	The old key is kept as active = 2 (the private key too): an agent that still holds the old
	public key asks for the new one at its next check-in, and the API signs the answer with the
	old private key so the agent can verify it. Older retired keys are kept as well, so an agent
	that was offline through more than one rotation can still catch up. Do not delete them.

	The old row is retired and the new one added in one transaction, there is never a moment
	without an active key. Returns (new key row, error message).
	"""
	try:
		private_pem, public_pem = siteKeyPair(bits)
		pub_hash = hashlib.md5(public_pem.encode('utf-8'), usedforsecurity=False).hexdigest()
		pri_hash = hashlib.md5(private_pem.encode('utf-8'), usedforsecurity=False).hexdigest()

		for row in MpSiteKeys.query.filter(MpSiteKeys.active == 1).all():
			row.active = 2
			row.request_new_key = 1

		new_key = MpSiteKeys(pubKey=public_pem, pubKeyHash=pub_hash, priKey=private_pem, priKeyHash=pri_hash,
							 active=1, request_new_key=0, mdate=datetime.now())
		db.session.add(new_key)
		db.session.commit()
		return new_key, None
	except Exception as e:
		db.session.rollback()
		return None, "Unable to rotate the site keys: %s" % e

def siteKeyStatus():
	"""Active and retired site keys for the Settings page (no private keys)."""
	rows = MpSiteKeys.query.filter(MpSiteKeys.active.in_([1, 2])).order_by(MpSiteKeys.rid.desc()).all()
	return [{'rid': r.rid, 'hash': r.pubKeyHash, 'active': r.active == 1,
			 'mdate': r.mdate.strftime('%Y-%m-%d %H:%M:%S') if r.mdate else ''} for r in rows]

def getSiteKeyData():

	keyData = {}
	keyData['pubKey'] = ""
	keyData['pubKeyHash'] = ""
	keyData['priKey'] = ""
	keyData['priKeyHash'] = ""

	_priKeyPath = ""
	_pubKeyPath = ""

	_priKeyPath = current_app.config['MP_SERVER_PRI_KEY']
	_pubKeyPath = current_app.config['MP_SERVER_PUB_KEY']

	if os.path.exists(_priKeyPath) and os.path.exists(_pubKeyPath):
		keyData['priKeyHash'] = md5ForFile(_priKeyPath)
		keyData['pubKeyHash'] = md5ForFile(_pubKeyPath)

		keyData['pubKey'] = open(_pubKeyPath, 'r').read()
		keyData['priKey'] = open(_priKeyPath, 'r').read()

	return keyData

def md5ForFile(fname):
	hash_md5 = hashlib.md5(usedforsecurity=False)
	with open(fname, "rb") as f:
		for chunk in iter(lambda: f.read(4096), b""):
			hash_md5.update(chunk)

	return hash_md5.hexdigest()

# Agent Config ---------------------------------------------------------------
def hasClientConfig():
	res = AgentConfig.query.filter(AgentConfig.isDefault == 1).first()
	if res is not None:
		return True
	else:
		return False

def addClientConfig():
	# Check for config
	print("- Adding Default Client Config Data")
	if hasClientConfig():
		print("\t! Default Client Config Data already exist")
		return False

	agentConf = {"AllowClient": "1", "AllowServer": "0", "Description": "Defautl Agent Config",
					"Domain": "Default", "PatchGroup": "Default", "Reboot": "1", "SWDistGroup": "Default",
					"MPProxyServerAddress": "AUTOFILL", "MPProxyServerPort": "3600", "MPProxyEnabled": "0",
					"MPServerAddress": "AUTOFILL", "MPServerPort": "3600", "MPServerSSL": "1",
					"CheckSignatures": "0", "MPServerAllowSelfSigned": "0"}

	# Create UUID
	_uuid = str(uuid.uuid4())
	# Add Agent Config
	db.session.add(AgentConfig(aid=_uuid, name="Default", isDefault="1", revision="0"))
	db.session.commit()
	print("\t* Default Agent Config Added")

	# Add Agent Config Data
	for key in agentConf.keys():
		db.session.add(AgentConfigData(aid=_uuid, akey=key, akeyValue=agentConf[key], enforced="0"))
		db.session.commit()
	print("\t* Default Agent Config Data Added")

	# Get & Set Revision Hash
	revHash = getRevisonForConfig(_uuid)
	if revHash != "NA":
		_hash = AgentConfig.query.filter(AgentConfig.aid == _uuid).first()
		_hash.revision = revHash
		db.session.commit()
	print("\t* Default Revision for Config Added")

def getRevisonForConfig(configID):

	res = AgentConfigData.query.filter(AgentConfigData.aid == configID).all()
	if res is not None:
		reslst = []
		for i in res:
			reslst.append(i.akeyValue.lower())

		reslststr = "".join(reslst)
		configHash = hashlib.md5(str(reslststr).encode('utf-8'), usedforsecurity=False).hexdigest()

		return configHash
	else:
		return "NA"

# Patch Group ----------------------------------------------------------------
def hasDefaultPatchGroup():
	res = MpPatchGroup.query.filter(MpPatchGroup.name=='Default').first()
	if res is not None:
		return True
	else:
		return False

def addDefaultPatchGroup(owner):
	# Check for config
	print("- Adding Default Patch Group")
	if hasDefaultPatchGroup():
		print("\t! Default Patch Group already exist")
		return False

	# Create UUID
	_uuid = str(uuid.uuid4())

	# Add group and owner together, so a failure does not leave a group without an owner
	db.session.add(MpPatchGroup(name="Default", id=_uuid, type="0"))
	db.session.add(PatchGroupMembers(user_id=owner, patch_group_id=_uuid, is_owner="1"))
	db.session.commit()
	print("\t* Default Patch Group Added")
	print("\t* Setting Default Patch Owner")

# SW Dist Group --------------------------------------------------------------
def hasDefaultSWGroup():
	res = MpSoftwareGroup.query.filter(MpSoftwareGroup.gName == 'Default').first()
	if res is not None:
		return True
	else:
		return False

def addDefaultSWGroup(owner):
	# Check for config
	print("- Adding Default Software Group")
	if hasDefaultSWGroup():
		print("\t! Default Software Group already exist")
		return False

	# Create UUID
	_uuid = str(uuid.uuid4())

	# Add Agent Config
	dts = datetime.now()
	# Add group and owner together, so a failure does not leave an orphaned owner row
	db.session.add(MpSoftwareGroup(gid=_uuid, gName="Default", gDescription="Default", gType="0", gHash='0', state='1', cdate=dts, mdate=dts))
	db.session.add(MpSoftwareGroupPrivs(gid=_uuid, uid=owner, isowner='1'))
	db.session.commit()
	print("\t* Default Software Group Added")
	print("\t* Default Software Group Owner Added")

# SUS Server Group -----------------------------------------------------------
def hasDefaultSUSGroup():
	res = MpAsusCatalogList.query.filter(MpAsusCatalogList.listid == '1').first()
	if res is not None:
		return True
	else:
		return False

def addDefaultSUSGroup():
	# Check for config
	print("- Adding Default Software Update Group")
	if hasDefaultSUSGroup():
		print("\t! Default Software Update Group already exist")
		return False

	# Add Default SUS Server Group
	db.session.add(MpAsusCatalogList(name="Default", listid='1', version="0"))
	db.session.commit()
	print("\t* Default Software Update Group Owner Added")

# Server Config --------------------------------------------------------------
def hasDefaultServerConfig():
	res = MpServer.query.filter(MpServer.isMaster == 1).first()
	if res is not None:
		return True
	else:
		return False

def addDefaultServerConfig():
	# Check for config
	print("- Adding Default Server Config")
	if hasDefaultServerConfig():
		print("\t! Default Server Config already exist")
		return False

	# Add Agent Config
	db.session.add(MpServer(listid='1', server="localhost", port="3600", useSSL='1', useSSLAuth='0', allowSelfSignedCert='1', isMaster='1', isProxy='0', active='0'))
	db.session.commit()
	print("\t* Default Server Config Added")

def hasDefaultServerList():
	res = MpServerList.query.filter(MpServerList.listid == 1).first()
	if res is not None:
		return True
	else:
		return False

def addDefaultServerList():
	# Check for config
	print("- Adding Default Server List")
	if hasDefaultServerList():
		print("\t! Default Server List already exist")
		return False

	# Add Agent Config
	db.session.add(MpServerList(listid='1', name="Default", version="0"))
	db.session.commit()
	print("\t* Default Server List Added")

# Client Groups ---------------------------------------------------------------
def hasDefaultClientGroup():
	res = MpClientGroups.query.filter(MpClientGroups.group_name == 'Default').first()
	if res is not None:
		return True
	else:
		return False

def addDefaultClientGroup(owner):
	# Check for config
	print("- Adding Default Client Group")
	if hasDefaultClientGroup():
		print("\t! Default Client Group already exist")
		return False

	# Add Agent Config
	_uuid = str(uuid.uuid4())
	db.session.add(MpClientGroups(group_id=_uuid, group_name="Default", group_owner=owner))
	db.session.commit()
	print("\t* Default Client Group Added")

def addDefaultTasksToClientGroup():
	# Check if Default group exists
	print("- Adding Default Tasks to Client Group")
	gid = None
	res = MpClientGroups.query.filter(MpClientGroups.group_name == 'Default').first()
	if res is not None:
		gid = res.group_id
	else:
		print("\t! Default client group does not exist, can not add default agent tasks.")
		return False

	# Check for default tasks
	hasTasks = hasDefaultClientGroupTasks(gid)
	if hasTasks == 0:
		# Add Tasks
		tasks = readDefaultTasks()
		for t in tasks:
			_task = MpClientTasks()
			setattr(_task, 'group_id', gid)
			for key, value in t.items():
				setattr(_task, key, value)
			db.session.add(_task)

		db.session.commit()
		print("\t* Default Tasks for Client Group Added")
		return True
	elif hasTasks == 2:
		print("\t! There was a problem getting the data on the default tasks.")
		return False

	return False

def hasDefaultClientGroupTasks(gid):
	if gid is None:
		return 2

	res = MpClientTasks.query.filter(MpClientTasks.group_id == gid).count()
	if res <= 0:
		return 0
	else:
		return 1

	# Return 2 if error, we should not get here
	return 2

def readDefaultTasks():
	tasks = None
	jFile = os.path.join(basedir, 'static/json/default_tasks.json')
	if os.path.exists(jFile):
		jData = read_config_file(jFile)
		tasks = jData['mpTasks']

	return tasks

def hasDefaultSettingsClientGroup():
	res = MpClientGroups.query.filter(MpClientGroups.group_name == 'Default').first()
	if res is not None:
		settings  = MpClientSettings.query.filter(MpClientSettings.group_id == res.group_id).all()
		if len(settings) >= 8:
			return True
		else:
			return False
	else:
		return False

def addDefaultSettingsClientGroup():
	# Check for config
	print("- Adding Default Settings to Client Group")
	if hasDefaultSettingsClientGroup():
		print("\t! Default Settings for Client Group already exist")
		return False

	# Add Agent Config
	clientGrp = MpClientGroups.query.filter(MpClientGroups.group_name == 'Default').first()
	groupID = clientGrp.group_id

	patchGroup = MpPatchGroup.query.filter(MpPatchGroup.name == 'Default').first()
	swGroup = MpSoftwareGroup.query.filter(MpSoftwareGroup.gName == 'Default').first()
	form = {'patch_group': patchGroup.id,
			'software_group': swGroup.gid,
			'inherited_software_group':'None',
			'allow_client':'1',
			'allow_server':'1',
			'allow_reboot':'1',
			'verify_signatures':'0',
			'patch_state':'Production',
			'pre_stage_patches':'1'}

	for key, value in form.items():
		mpcs = MpClientSettings()
		setattr(mpcs, 'group_id', groupID)
		setattr(mpcs, 'key', key)
		setattr(mpcs, 'value', str(value))
		db.session.add(mpcs)

	db.session.commit()
	print("\t* Default Settings for Client Group Added")
	return True

# Upgrade Tasks ---------------------------------------------------------------
def addUnassignedClientsToGroup():
	# Check for config
	res0 = MpClientGroups.query.filter(MpClientGroups.group_name == 'Default').first()
	res1 = MpClient.query.all()
	res2 = MpClientGroupMembers.query.all()

	default_gid = 0
	if res0:
		default_gid = res0.group_id
	else:
		return

	clients_in_group = []
	for x in res2:
		clients_in_group.append(str(x.cuuid))

	for x in res1:
		if x.cuuid in clients_in_group:
			continue
		else:
			db.session.add(MpClientGroupMembers(group_id=default_gid, cuuid=x.cuuid))

	db.session.commit()
