from flask import Blueprint
from flask_restful import Api

software_6 = Blueprint('software_6', __name__)
software_6_api = Api(software_6)

from . import routes
