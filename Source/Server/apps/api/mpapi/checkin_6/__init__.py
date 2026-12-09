from flask import Blueprint
from flask_restful import Api

checkin_6 = Blueprint('checkin_6', __name__)
checkin_6_api = Api(checkin_6)

from . import routes
