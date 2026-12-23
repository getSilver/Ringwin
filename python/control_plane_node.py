"""Run the existing authenticated Web control plane with configured public scanning."""
import argparse
from contextlib import ExitStack, contextmanager, nullcontext
import getpass
import json
import os
from pathlib import Path
import secrets
import socket
import struct
import subprocess
import threading

import release_lifecycle
import strategy_instance
import strategy_package

from control_plane import CommandServer
from control_plane_web import ControlPlaneApp, ProjectionProvider, make_handler
from http.server import ThreadingHTTPServer


DEFAULT_PROJECTION_PROBE = Path(__file__).resolve().parents[1] / "zig-out" / "bin" / (
    "ringwin-control-projection.exe" if os.name == "nt" else "ringwin-control-projection")


def _receive(stream, size):
    result = bytearray()
    while len(result) < size:
        chunk = stream.recv(size - len(result))
        if not chunk:
            raise OSError("engine authority disconnected")
        result.extend(chunk)
    return result


def relay_engine_strategy(web, engine, *, pair_approval=False, native=False, engine_lock=None):
    """Forward only supervisor-authorized framed operations on the Engine connection."""
    commands = {b"P"}
    if pair_approval:
        commands.add(b"Q")
    if native:
        commands.add(b"T")
    limit = EngineStrategyAuthority.max_frame_bytes
    try:
        while True:
            header = _receive(web, 5)
            size, = struct.unpack("<I", header[1:])
            if bytes(header[:1]) not in commands or not 0 < size <= limit:
                raise ValueError("invalid strategy request")
            frame = header + _receive(web, size)
            with engine_lock if engine_lock is not None else nullcontext():
                engine.sendall(frame)
                reply = _receive(engine, 4)
                size, = struct.unpack("<I", reply)
                if not 0 < size <= limit:
                    raise ValueError("invalid strategy response")
                payload = _receive(engine, size)
            web.sendall(reply + payload)
    except (OSError, ValueError):
        web.close()


class EngineStrategyAuthority:
    """Use the bounded engine authority relay supplied by the node supervisor."""

    max_frame_bytes = 256 * 1024

    native_operations = ("native_prepare", "native_catchup", "control", "status", "fault", "restart",
                         "native_dynamic_bind", "native_dynamic_status", "native_dynamic_recover",
                         "native_dynamic_stage", "native_dynamic_cutover", "native_dynamic_resolve", "native_dynamic_restore")

    def __init__(self, stream, *, native=False):
        self.stream = stream
        self.native = native
        stream.settimeout(30 if native else 3)
        self.lock = threading.Lock()

    def request(self, value):
        operation = value.get("operation")
        mutations = ("approve_pair", "revoke_pair")
        receipts = ("pair_approval_status", "pair_revocation_status")
        native = self.native and operation in self.native_operations
        strategy_package.require(native or operation in ("pair_trading_list", "strategy_instances", "pair_authorization_version", "shadow_order", "preview_shadow_pair")
                                 or operation in mutations + receipts,
                                 "engine strategy operation unavailable")
        data = strategy_package.canonical(value)
        strategy_package.require(len(data) <= self.max_frame_bytes, "engine request too large")
        with self.lock:
            try:
                command = b"T" if native else b"Q" if operation in mutations else b"P"
                self.stream.sendall(command + struct.pack("<I", len(data)) + data)
                size, = struct.unpack("<I", _receive(self.stream, 4))
                if not 0 < size <= self.max_frame_bytes:
                    raise OSError("invalid engine response size")
                result = json.loads(_receive(self.stream, size))
                if type(result) is not dict:
                    raise OSError("invalid engine response")
                if set(result) == {"error"} and type(result["error"]) is str:
                    error = result["error"]
                elif native:
                    return result
                elif operation == "strategy_instances":
                    if set(result) != {"instances"} or type(result["instances"]) is not list:
                        raise OSError("invalid engine strategy instances")
                    return result
                elif operation == "pair_trading_list" and set(result) == {"pairs"} and (
                        result["pairs"] is None or type(result["pairs"]) is list):
                    return result
                elif operation == "pair_authorization_version" and set(result) == {"core_version"} and (
                        isinstance(result["core_version"], str) and result["core_version"].isdigit()):
                    return result
                elif operation == "preview_shadow_pair" and result.get("status") in ("applicable", "rejected"):
                    return result
                elif operation in mutations + receipts and result.get("status") in (
                        "accepted", "rejected", "unknown") and result.get("identity") == value.get("identity"):
                    if result["status"] == "accepted" and any(
                            type(result.get(field)) is not str or not result[field].isascii()
                            or not result[field].isdigit() or int(result[field]) == 0
                            for field in ("core_version", "barrier")):
                        raise OSError("invalid engine receipt version or barrier")
                    return result
                else:
                    raise OSError("invalid engine response")
            except (OSError, ValueError):
                self.stream.close()
                raise
        raise ValueError(error)

    def instances(self):
        return self.request({"operation": "strategy_instances"})["instances"]


@contextmanager
def open_node_web(*, directory, ui_path, port, projection, command_server, release_manager=None,
                  lifecycle_outbox=None, instance_source=None, engine_strategy_reader=None,
                  engine_strategy_authority=None, engine_strategy_query=None, shadow_enabled=False):
    """Open the Web control plane. The node drives committed input via app.instance_manager."""
    if instance_source is not None and instance_source.authority is None:
        raise ValueError("strategy instance access requires node authority")
    if lifecycle_outbox is not None and release_manager is None:
        raise ValueError("lifecycle outbox requires strategy release management")

    with ExitStack() as cleanup:
        cleanup.callback(command_server.close)
        app = ControlPlaneApp(str(directory), command_server, ui_path=str(ui_path),
                              projection_provider=projection, release_manager=release_manager,
                              lifecycle_outbox=lifecycle_outbox, instance_source=instance_source,
                              engine_strategy_reader=engine_strategy_reader,
                              engine_strategy_authority=engine_strategy_authority,
                              engine_strategy_query=engine_strategy_query, shadow_enabled=shadow_enabled)
        cleanup.callback(app.scanner_runtime.close)
        if app.instance_manager is not None:
            cleanup.callback(app.instance_manager.close)
        if not app.passphrases.exists():
            status, result = app.setup(getpass.getpass("Owner passphrase: "))
            if status != 200:
                raise ValueError(result)
            print(json.dumps(result))
        with ThreadingHTTPServer(("127.0.0.1", port), make_handler(app)) as server:
            server.daemon_threads = True
            yield app, server


def native_strategy_services(path, authority):
    config = json.loads(path.read_bytes())
    strategy_package.fields(config, {"release_root", "version_root", "release_records", "release_key",
                                     "control_key", "native_inventory", "shard", "placement"})
    key = Path(config["control_key"]).read_bytes()
    signing_key = Path(config["release_key"]).read_bytes()
    strategy_package.require(len(key) == len(signing_key) == 32, "invalid strategy signing key length")
    inventory = json.loads(Path(config["native_inventory"]).read_bytes())
    applier = release_lifecycle.FilesystemApplier(config["version_root"],
                                                lambda command: subprocess.run(command, check=True))
    releases = release_lifecycle.ReleaseManager(config["release_root"], config["version_root"],
        config["release_records"], signing_key, lambda artifact: False, applier,
        strategy_policy={"native_build": inventory})
    source = strategy_instance.CandidateSource(shard=config["shard"], **config["placement"],
                                               batches=(), authority=authority)
    return releases, source, key


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--ui", type=Path, required=True)
    parser.add_argument("--core-directory", type=Path, help="Directory containing the core shard journals")
    parser.add_argument("--projection-probe", type=Path, default=DEFAULT_PROJECTION_PROBE)
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--shadow", action="store_true", help="Enable the isolated BTC virtual execution pilot")
    parser.add_argument("--engine-authority-fd", type=int,
                        help="Supervisor-provided relay for engine strategy queries and pair approval changes")
    parser.add_argument("--engine-pair-approval", action="store_true",
                        help="Use a supervisor relay authorized to forward pair approval and revocation frames")
    parser.add_argument("--native-strategy-config", type=Path,
                        help="Installed native release and placement configuration for a strategy-enabled relay")
    args = parser.parse_args()
    if (args.engine_pair_approval or args.native_strategy_config) and args.engine_authority_fd is None:
        parser.error("strategy mutations require --engine-authority-fd")
    if args.shadow and args.engine_authority_fd is not None:
        parser.error("--shadow requires a standalone scanner")
    args.directory.mkdir(parents=True, exist_ok=True)
    core_directory = args.core_directory or args.directory
    if not core_directory.is_dir():
        parser.error("--core-directory must be an existing directory")
    provider = ProjectionProvider(str(core_directory.resolve()), str(args.projection_probe.resolve()))
    with ExitStack() as cleanup:
        authority = None
        if args.engine_authority_fd is not None:
            if not hasattr(socket, "AF_UNIX"):
                parser.error("--engine-authority-fd requires Unix sockets")
            stream = cleanup.enter_context(socket.socket(
                socket.AF_UNIX, socket.SOCK_STREAM, 0, fileno=args.engine_authority_fd))
            authority = EngineStrategyAuthority(stream, native=args.native_strategy_config is not None)
        releases, source, key = (native_strategy_services(args.native_strategy_config, authority)
                                 if args.native_strategy_config else (None, None, secrets.token_bytes(32)))
        _, server = cleanup.enter_context(open_node_web(
            directory=args.directory, ui_path=args.ui, port=args.port, projection=provider,
            command_server=CommandServer(key), release_manager=releases, instance_source=source,
            engine_strategy_reader=authority.instances if authority and source is None else None,
            engine_strategy_authority=authority if args.engine_pair_approval else None,
            engine_strategy_query=authority.request if authority else None, shadow_enabled=args.shadow))
        print("Web control plane: http://127.0.0.1:" + str(server.server_port), flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
