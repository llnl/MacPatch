from flask import Blueprint
from flask_restful import Api

register_6 = Blueprint('register_6', __name__)
register_6_api = Api(register_6)

from . import routes
