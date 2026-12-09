from flask import Blueprint
from flask_restful import Api

aws_6 = Blueprint('aws_6', __name__)
aws_6_api = Api(aws_6)

from . import routes
