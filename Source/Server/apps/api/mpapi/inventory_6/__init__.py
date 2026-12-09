from flask import Blueprint
from flask_restful import Api

inventory_6 = Blueprint('inventory_6', __name__)
inventory_6_api = Api(inventory_6)

from . import routes, osq_routes
