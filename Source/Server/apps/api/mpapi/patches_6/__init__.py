from flask import Blueprint
from flask_restful import Api

patches_6 = Blueprint('patches_6', __name__)
patches_6_api = Api(patches_6)

from . import routes
