"""A loopback Bot API for testing Symphony's real Telegram polling and replies."""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Telegram(ThreadingHTTPServer):
    def __init__(self, projects):
        super().__init__(("127.0.0.1", 0), Handler)
        self.bots = {
            name: {"token": f"{91000 + index}:symphony-fixture-{name}_private",
                   "chat_id": 647000 + index, "offset": 0, "updates": [], "messages": [],
                   "callbacks": {}, "next_update": 1, "next_message": 1}
            for index, name in enumerate(projects)
        }
        self.lock = threading.Lock()
        self.errors = []

    @property
    def endpoint(self):
        return f"http://127.0.0.1:{self.server_port}"

    def token(self, project):
        return self.bots[project]["token"]

    def message(self, project, text, *, reply_to=None, chat_id=None):
        with self.lock:
            bot = self.bots[project]
            chat = bot["chat_id"] if chat_id is None else chat_id
            message = {"message_id": 100_000 + bot["next_update"], "chat": {"id": chat, "type": "private"},
                       "from": {"id": chat}, "text": text}
            if reply_to is not None:
                message["reply_to_message"] = {"message_id": reply_to}
            return self.enqueue(bot, "message", message)

    def callback(self, project, message, button, *, chat_id=None):
        markup = message["reply_markup"]["inline_keyboard"]
        [data] = [entry["callback_data"] for row in markup for entry in row if entry["text"] == button]
        with self.lock:
            bot = self.bots[project]
            chat = bot["chat_id"] if chat_id is None else chat_id
            key = f"fixture-callback-{bot['next_update']}"
            callback = {"id": key, "data": data, "from": {"id": chat},
                        "message": {"message_id": message["message_id"], "chat": {"id": chat, "type": "private"}}}
            return self.enqueue(bot, "callback_query", callback), key

    def enqueue(self, bot, kind, payload):
        update = bot["next_update"]
        bot["next_update"] += 1
        bot["updates"].append({"update_id": update, kind: payload})
        return update

    def consumed(self, project, update):
        with self.lock:
            return self.bots[project]["offset"] > update

    def messages(self, project):
        with self.lock:
            return list(self.bots[project]["messages"])

    def latest_message_id(self, project):
        with self.lock:
            return self.bots[project]["next_message"] - 1

    def callback_result(self, project, callback_id):
        with self.lock:
            return self.bots[project]["callbacks"].get(callback_id)

    def respond(self, path, params):
        path_token, method = path.rsplit("/", 1)
        name, bot = next(((name, bot) for name, bot in self.bots.items()
                          if path_token == "/bot" + bot["token"]), (None, None))
        assert bot is not None, "Unexpected fixture Bot API credentials"
        if method == "getMe":
            assert params == {}
            return {"id": bot["chat_id"] + 100, "username": f"{name}_symphony_fixture_bot", "is_bot": True}
        if method == "getUpdates":
            assert params["timeout"] == 20 and set(params["allowed_updates"]) == {"message", "callback_query"}
            offset = params.get("offset")
            assert offset is None or (isinstance(offset, int) and 0 < offset <= bot["next_update"])
            if offset is not None:
                bot["offset"] = max(bot["offset"], offset)
            return [update for update in bot["updates"] if update["update_id"] >= bot["offset"]]
        if method == "sendMessage":
            assert params["chat_id"] == bot["chat_id"] and isinstance(params["text"], str)
            message = {"message_id": bot["next_message"], **params}
            bot["next_message"] += 1
            bot["messages"].append(message)
            return {"message_id": message["message_id"], "chat": {"id": bot["chat_id"], "type": "private"}}
        if method == "answerCallbackQuery":
            callback_id = params["callback_query_id"]
            assert callback_id in {u["callback_query"]["id"] for u in bot["updates"] if "callback_query" in u}
            bot["callbacks"][callback_id] = params["text"]
            return True
        if method == "editMessageReplyMarkup":
            assert params["chat_id"] == bot["chat_id"]
            assert params["message_id"] in {m["message_id"] for m in bot["messages"]}
            assert params["reply_markup"] == {"inline_keyboard": []}
            # The original keyboard is retained in the fixture to replay old callbacks.
            return True
        raise AssertionError(f"Unexpected Bot API method {method}")


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):  # noqa: N802 (stdlib HTTP callback)
        with self.server.lock:
            try:
                payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                result = self.server.respond(self.path, payload)
                code, body = 200, {"ok": True, "result": result}
            except (AssertionError, KeyError, ValueError) as error:
                self.server.errors.append(str(error))
                code, body = 400, {"ok": False}
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, _format, *_args):
        pass
