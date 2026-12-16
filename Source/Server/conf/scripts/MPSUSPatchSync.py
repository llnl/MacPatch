#!/opt/MacPatch/Server/apps/env/server/bin/python3

'''
 Copyright (c) 2026, Lawrence Livermore National Security, LLC.
 Produced at the Lawrence Livermore National Laboratory (cf, DISCLAIMER).
 Written by Charles Heizer <heizer1 at llnl.gov>.
 LLNL-CODE-636469 All rights reserved.

 This file is part of MacPatch, a program for installing and patching
 software.

 MacPatch is free software; you can redistribute it and/or modify it under
 the terms of the GNU General Public License (as published by the Free
 Software Foundation) version 2, dated June 1991.

 MacPatch is distributed in the hope that it will be useful, but WITHOUT ANY
 WARRANTY; without even the IMPLIED WARRANTY OF MERCHANTABILITY or FITNESS
 FOR A PARTICULAR PURPOSE. See the terms and conditions of the GNU General Public
 License for more details.

 You should have received a copy of the GNU General Public License along
 with MacPatch; if not, write to the Free Software Foundation, Inc.,
 59 Temple Place, Suite 330, Boston, MA 02111-1307 USA
'''

'''
    Script: MPSUSPatchSync
    Version: 1.7.1

    Description: This Script read all of the patch information
    from the apple software update sucatlog files and post the
    info to the MacPatch database.

    Requirements:
    Python, the requests Library is required use pip or easy_install

    Sample Config JSON:

    {
        "description" : "Configuration settings for SUS Patch loader",
        "settings": {
            "ASUSServer": "swscan.apple.com",
            "Catalogs": [
                {
                    "osver": "10.9",
                    "catalogurl":"/content/catalogs/others/index-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog",
                    "enabled": true
                },
                {
                    "osver": "10.10",
                    "catalogurl":"/content/catalogs/others/index-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog",
                    "enabled": true
                },
                {
                    "osver": "10.11",
                    "catalogurl":"/content/catalogs/others/index-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog",
                    "enabled": false
                }
            ],
            "MPServerAddress":"localhost",
            "MPServerPort":"3600",
            "MPServerUseSSL": true
        }
    }
'''

import datetime
import logging
import os
import argparse
import re
import json
import requests
import xml.etree.ElementTree as ET
import base64
import sys
import hashlib
import plistlib
import fnmatch
import urllib3
from concurrent.futures import ThreadPoolExecutor
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry
from dotenv import dotenv_values

MP_SRV_BASE  = "/opt/MacPatch/Server"
logFileName  = "MPSUSPatchSync.log"
logFile      = MP_SRV_BASE+"/logs/"+logFileName
loaderConf   = MP_SRV_BASE+"/etc/patchloader.json"
mpGlobalFile = MP_SRV_BASE+"/apps/.mpglobal"

# Define logging for global use
logger = logging.getLogger('MPSUSPatchSync')
_par_dir = os.path.abspath(os.path.join(logFile, os.pardir))
if not os.path.exists(_par_dir):
    logFile = "/tmp/"+logFileName
    print("Changing log file location to " + logFile)

# Variables That Can be Changed
# The API key is MP_API_KEY in .mpglobal (or the environment), it must match the API server's key.
def readAPIKey():
    key = os.environ.get('MP_API_KEY')
    if not key and os.path.exists(mpGlobalFile):
        # Same parser the API and Console use, so quoting behaves the same
        key = dotenv_values(mpGlobalFile).get('MP_API_KEY')
    return key.strip() if key else None

wsPostKey       = readAPIKey()

# Seconds to wait for Apple and for the MacPatch server, so a stuck connection cannot hang the job
HTTP_TIMEOUT    = 30
# Distribution files are fetched this many at a time
FETCH_WORKERS   = 8

# Do not Change
susConfig = {}
wsPostAPIURI    = '/api/v1/sus/patches/apple'
wsPostVersion   = "1.0.0"

# --------------------------------------------
# Define Main Methods
# --------------------------------------------

def newSession():
    """A requests session that reuses connections and retries Apple's occasional 5xx / dropped connections."""
    session = requests.Session()
    retry = Retry(total=3, backoff_factor=1, status_forcelist=(500, 502, 503, 504), allowed_methods=('GET',))
    adapter = HTTPAdapter(max_retries=retry, pool_connections=FETCH_WORKERS, pool_maxsize=FETCH_WORKERS)
    session.mount('http://', adapter)
    session.mount('https://', adapter)
    return session

httpSession = newSession()

def b64text(text):
    """Base64 of text as a str. A str serializes to JSON everywhere, bytes does not."""
    return base64.b64encode(text.encode('utf-8')).decode('ascii')

def createWSApiKeyHash(key, datetimestamp):

    apiKeyFormat = "%s-%s" % (key, datetimestamp)
    _apiKeyHash  = hashlib.sha1(apiKeyFormat.encode('utf-8')).hexdigest()
    return _apiKeyHash.lower()

def returnVersionFromCDATAString(aStr):
    _str = aStr.replace("'", '')
    _str = _str.replace("\"", '')
    _str = _str.replace(";", '')
    return _str.split("=")[1].strip()

def returnDateTimeAsString(aDate):
    # Converts a datetime object to string, needed for JSON
    return aDate.strftime('%Y-%m-%d %H:%M:%S')

def readDistributionFile(distURL):

    distData = {}
    distData['name'] = ''
    distData['suname'] = ''
    distData['restart'] = 'NoRestart'
    distData['version'] = None
    distData['title'] = ''
    distData['description'] = ''

    try:
        r = httpSession.get(distURL, timeout=HTTP_TIMEOUT)
    except requests.exceptions.RequestException as e:
        logger.error("Error reading distribution file (%s): %s" % (distURL, e))
        return distData
    if r.status_code == requests.codes.ok:

        root = ET.fromstring(r.text.encode('utf-8'))
        c = root.findall("./choice[@suDisabledGroupID]")

        if len(c) == 1:
            for x in c:
                distData['name'] = x.get('suDisabledGroupID','')
                distData['title'] = x.get('title','')
                distData['version'] = x.get('versStr','')
                if len(x) >= 1:
                    distData['restart'] = x[0].get('onConclusion','NoRestart')
                    distData['suname'] = distData['name'] + "-" + distData['version']

        _strings = root.findtext("./localization/strings")

        # Get Title
        if distData['title'] == '' or distData['title'] == 'SU_TITLE':
            if _strings is not None:
                _su_title = re.findall(r'(?<="SU_TITLE" =).?"(.*)(?=\"|\';)', _strings)
                if len(_su_title) >= 1:
                    distData['title'] = _su_title[0]

        if 'major-os-update=\"true\"' in r.text:
            # This addresses new Apple format where restart info is not stored in dist file
            # All major updates require restart
            distData['restart'] = 'RequireRestart'

        # Get Version
        if distData['version'] == '' or distData['version'] == None or distData['version'] == 'SU_VERS':
            if _strings is not None:
                _su_vers = re.findall(r'(?<="SU_VERS" =).?"(.*)(?=\"|\';)', _strings)
                if len(_su_vers) >= 1:
                    distData['version'] = _su_vers[0]

        # Get Description
        if distData['description'] == None or distData['description'] == '':
            if _strings is not None:
                _desc = re.findall(r'(?<="SU_DESCRIPTION" =).?\'(.*)(?<=</html>)', _strings, re.DOTALL | re.MULTILINE)
                if len(_desc) >= 1:
                    descASCII = _desc[0].encode('ascii', 'ignore').decode('ascii')
                    distData['description'] = b64text(descASCII)

        # Some of apples patches now have a space where the version number
        # would go, patch wont install without the space
        if distData['version'] == None or distData['version'] == '' or distData['version'] == ' ':
            distData['suname'] = distData['name'] + "- "
        else:
            distData['suname'] = distData['name'] + "-" + distData['version']

    else:
        logger.error("Error reading distribution file (%s), HTTP %s." % (distURL, r.status_code))

    return distData

def postDataToWebService(patches, config):

    httpPrefix = "http"
    if config['MPServerUseSSL'] == True:
        httpPrefix = "https"

    # Zero padded, so Jan 11 01:05 and Nov 1 01:05 cannot produce the same value. The server hashes it as received.
    dts     = datetime.datetime.now().strftime('%Y%m%d%H%M')
    if not wsPostKey:
        logger.error("MP_API_KEY is not set in " + mpGlobalFile + ", unable to post patch data.")
        print("MP_API_KEY is not set in " + mpGlobalFile)
        return False
    apiKey  = createWSApiKeyHash(wsPostKey,dts)
    _url    = httpPrefix + "://" + str(config['MPServerAddress']) + ":" + str(config['MPServerPort']) + wsPostAPIURI
    logger.debug("Post URL: "+ _url)

    payload = {'type': 'json' , 'data': json.dumps(patches)}
    headers = {'X-API-Key': apiKey, 'MPVersion-API': wsPostVersion, 'X-API-TS': dts, 'X-AGENT-ID': 'MacPatch', 'X-AGENT-VER': '99'}

    # TLS is checked unless the config sets "MPServerVerifySSL": false (a self-signed server certificate)
    verify = config.get('MPServerVerifySSL', True)
    if not verify:
        urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

    try:
        request = requests.post(_url, data=payload, verify=verify, headers=headers, timeout=HTTP_TIMEOUT)
        logger.debug("Post status code: %s" % request.status_code)
        if request.status_code in [200, 201, 202]:
            logger.info("Data post was successful.")
            logger.info(request.text)
            return True
        logger.error("Data post was not successful (HTTP %s)." % request.status_code)
        logger.error(request.text)

    except requests.exceptions.RequestException as e:
        logger.error(e)

    return False

def readSUSCatalogFile(sucatalog, filterList=[], asFile=False):

    prefs = None
    if asFile:
        with open(sucatalog, 'rb') as fh:
            prefs = plistlib.load(fh)
    else:
        try:
            r = httpSession.get(sucatalog, timeout=HTTP_TIMEOUT)
        except requests.exceptions.RequestException as e:
            logger.error("Unable to read catalog %s: %s" % (sucatalog, e))
            return None
        if r.status_code == requests.codes.ok:
            prefs = plistlib.loads(r.content)
        else:
            logger.error("Unable to read catalog %s, HTTP %s." % (sucatalog, r.status_code))

    if not prefs:
        return None

    productKeys = list(prefs['Products'].keys())
    patches = []

    logger.info("Found " + str(len(productKeys)) + " to process." )

    # The distribution files are the slow part (one request each), fetch them in parallel. Results keep
    # the order of the catalog.
    distURLs = {}
    for key in productKeys:
        dists = prefs['Products'][key].get("Distributions") or {}
        url = dists.get('en') or dists.get('English') or ""
        if url:
            distURLs[key] = url
    with ThreadPoolExecutor(max_workers=FETCH_WORKERS) as pool:
        distResults = dict(zip(distURLs.keys(), pool.map(readDistributionFile, distURLs.values())))

    for key in productKeys:

        logger.info("Processing key " + key )

        patch = {}
        patch['akey'] = key
        if "PostDate" in prefs['Products'][key]:
            patch['postdate'] = returnDateTimeAsString(prefs['Products'][key]['PostDate'])
        else:
            patch['postdate'] = '1984-01-01 00:00:00'
        if len(prefs['Products'][key]['Packages']) > 0 and "Size" in prefs['Products'][key]['Packages'][0]:
            patch['size'] = str(prefs['Products'][key]['Packages'][0]['Size'])
        else:
            patch['size'] = '0'

        patch['title'] = 'NA'
        patch['description'] = b64text('NA')
        patch['name'] = ''
        patch['suname'] = 'NA'
        patch['restart'] = ''
        patch['version'] = '1.0.0'

        if "ServerMetadataURL" in prefs['Products'][key]:
            patch['ServerMetadataURL'] = prefs['Products'][key]["ServerMetadataURL"]
        else:
            patch['ServerMetadataURL'] = ""

        if "Distributions" in prefs['Products'][key]:
            if "en" in prefs['Products'][key]["Distributions"]:
                patch['Distribution'] = prefs['Products'][key]["Distributions"]['en']
            elif "English" in prefs['Products'][key]["Distributions"]:
                patch['Distribution'] = prefs['Products'][key]["Distributions"]['English']
            else:
                patch['Distribution'] = ""
        else:
            patch['Distribution'] = ""

        if key in distResults:
            patch.update(distResults[key].copy())

        # Make sure we dont have an empty patch name
        if len(patch['name']) <= 2:
            patch['name'] = patch['akey']
            if patch['version'] is None:
                patch['version'] = ''
            patch['suname'] = patch['akey']+'-'+patch['version']

        # If we end up with a empty title check to see if we got one from the dist file
        if patch['title'] == 'NA':
            if patch.get('titleAlt', 'NA') != 'NA':
                patch['title'] = patch['titleAlt']


        patch.pop("titleAlt", None)
        patch.pop("ServerMetadataURL", None)
        patch.pop("Distribution", None)

        containsFilterItem = False
        if len(filterList) >= 1:
            for f in filterList:
                if fnmatch.fnmatch(patch['title'], f):
                    containsFilterItem = True
                    break

        if patch['akey'] in patch['suname']:
            containsFilterItem = True

        if containsFilterItem == False:
            logger.info("Adding patch: " + str(patch['suname']))
            patches.append(patch)
        else:
            logger.info("Excluding patch: " + str(patch['suname']))

    return patches

def main():
    '''Main command processing'''
    parser = argparse.ArgumentParser(description='Process some args.')
    parser.add_argument('--config', help="MacPatch SUS Config file", required=False, default=loaderConf)
    parser.add_argument('--debug', help='Set log level to debug', action='store_true')
    parser.add_argument('--data', help="JSON results file", required=False)
    parser.add_argument('--save', help='Saves patches as JSON file', action='store_true')
    parser.add_argument('--out', help='File --save writes to', required=False, default='/tmp/SUSPatches.json')
    parser.add_argument('--noPost', help='Does not post patches to server', action='store_true')
    parser.add_argument('--echo', help='Also show the log output on the console', action='store_true')
    args = parser.parse_args()

    # Setup Logging
    try:
        hdlr = logging.FileHandler(logFile)
        formatter = logging.Formatter('%(asctime)s %(levelname)s --- %(message)s')
        hdlr.setFormatter(formatter)
        logger.addHandler(hdlr)

        if args.echo:
            # Same lines, same format and same level as the log file
            echo = logging.StreamHandler(sys.stdout)
            echo.setFormatter(formatter)
            logger.addHandler(echo)

        if args.debug:
            logger.setLevel(logging.DEBUG)
        else:
            logger.setLevel(logging.INFO)

    except Exception as e:
        print("%s" % e)
        sys.exit(1)

    # Read and Parse Config
    config_data = None
    settings = None
    if args.config:
        if not os.path.exists(args.config):
            print("Unable to open " + args.config +". File not found.")
            sys.exit(1)

        with open(args.config) as fh:
            config_data = json.load(fh)
        if "settings" in config_data:
            settings = config_data['settings']
        else:
            print("Structure of config files is not correct.")
            sys.exit(1)


    logger.info('# ------------------------------------------------------')
    logger.info('# Starting SUS patch sync'                               )
    logger.info('# ------------------------------------------------------')

    if args.data != None:
        if os.path.exists(args.data):
            with open(args.data, 'r') as fh:
                patches = json.load(fh)
        else:
            print("Unable to open " + args.data +". File not found.")
            sys.exit(1)
    else:
        # Build the Catalogs Array to get the Patches from
        catalogs = []
        if 'Catalogs' in settings:
            # The port may be a number or a string in the config
            _port = int(settings.get('ASUSServerPort', 80))

            for cat in settings['Catalogs']:
                if cat.get('enabled') == True:
                    if _port != 80:
                        catStr = "http://%s:%d%s" % (settings['ASUSServer'], _port, cat['catalogurl'])
                    else:
                        catStr = "http://%s%s" % (settings['ASUSServer'], cat['catalogurl'])

                    catalogs.append(catStr)

        else:
            logger.error('Cant find Catalogs key.')
            print("Cant find Catalogs key in the config.")
            sys.exit(1)

        # Read each catalog and parse each patch
        _patches = []
        patchesRaw = []
        for catalog in catalogs:
            logger.info("Parsing catalog %s" % os.path.basename(catalog))
            if 'filter' in settings:
                _patches = readSUSCatalogFile(catalog,settings['filter'])
            else:
                _patches = readSUSCatalogFile(catalog)

            if _patches is None:
                logger.error("Skipping catalog %s, it could not be read." % catalog)
                continue
            patchesRaw.extend(_patches)

        if not patchesRaw:
            logger.error("No patches were read from any catalog, nothing to post.")
            print("No patches were read from any catalog, nothing to post.")
            sys.exit(1)

        # Remove any duplicate keys from the array before posting
        logger.info("Total patches found %d, begin removing duplicates." % len(patchesRaw))
        patches = list({v['akey']:v for v in patchesRaw}.values())
        logger.info("Total patches %d to post to web service." % len(patches))


    if args.noPost:
        logger.info("Posting patches to web service is disabled")
        print("Posting patches to web service is disabled, using the --noPost arg.")
    else:
        logger.info("Posting patches to web service")
        posted = postDataToWebService(patches,settings)

    if args.save:
        with open(args.out, "w") as fh:
            json.dump(patches, fh)
        logger.info("Saved patches to " + args.out)

    # A failed post is a failed run, so cron and monitoring see it
    if not args.noPost and not posted:
        sys.exit(1)

if __name__ == '__main__':
    main()