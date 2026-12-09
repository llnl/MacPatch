from flask import Blueprint
from flask_restful import Api

status_6 = Blueprint('status_6', __name__)
status_6_api = Api(status_6)

from . import routes
