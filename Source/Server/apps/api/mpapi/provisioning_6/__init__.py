from flask import Blueprint
from flask_restful import Api

provisioning_6 = Blueprint('provisioning_6', __name__)
provisioning_6_api = Api(provisioning_6)

from . import routes
