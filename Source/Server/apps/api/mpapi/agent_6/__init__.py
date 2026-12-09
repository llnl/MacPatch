from flask import Blueprint
from flask_restful import Api

agent_6 = Blueprint('agent_6', __name__)
agent_6_api = Api(agent_6)

from . import routes
