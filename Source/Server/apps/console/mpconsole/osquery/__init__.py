from flask import Blueprint

osquery = Blueprint('osquery', __name__)

from . import views
