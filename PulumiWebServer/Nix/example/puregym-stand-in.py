"""A stand-in for PureGym's API, for the VM test: the few endpoints which the PureGym server uses.

It issues a token only for the email address and PIN given as its arguments, sent as PureGym's
app sends them, and answers the API only with that token. It knows one gym, with seven people in.
"""

import json
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
from typing import Any

EMAIL, PIN, PORT = sys.argv[1], sys.argv[2], int(sys.argv[3])
TOKEN = "stand-in-token"


class StandIn(BaseHTTPRequestHandler):
    def reply(self, status: int, body: Any) -> None:
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def do_POST(self) -> None:
        if self.path != "/connect/token":
            return self.reply(404, {})
        form = urllib.parse.parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        expected = {
            "grant_type": ["password"],
            "username": [EMAIL],
            "password": [PIN],
            "scope": ["pgcapi"],
            "client_id": ["ro.client"],
        }
        if form != expected:
            return self.reply(400, {"error": "invalid_grant"})
        self.reply(200, {"access_token": TOKEN, "expires_in": 3600, "token_type": "Bearer", "scope": "pgcapi"})

    def do_GET(self) -> None:
        if self.headers.get("Authorization") != f"Bearer {TOKEN}":
            return self.reply(401, {})
        if self.path == "/api/v2/gyms/":
            return self.reply(200, [{"Id": 19, "Name": "Stand In Gym", "Status": 1, "Location": {}}])
        if self.path == "/api/v2/gymSessions/gym?gymId=19":
            return self.reply(200, {"TotalPeopleInGym": 7, "TotalPeopleInClasses": 0, "MaximumCapacity": 0})
        self.reply(404, {})


HTTPServer(("0.0.0.0", PORT), StandIn).serve_forever()
