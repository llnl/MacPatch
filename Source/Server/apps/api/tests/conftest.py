import os, sys
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..'))

# the API refuses to start without a Redis host; tests use an in-memory broker, this only satisfies the check
os.environ.setdefault('REDIS_HOST', 'test-redis')
