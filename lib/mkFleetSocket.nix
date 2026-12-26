# Socket unit for a Fleet `Accept=yes` service: bounded connections and queue,
# removed on stop, and never world-accessible. Invalid input fails evaluation.
{
  description,
  listenStream,
  socketGroup,
  maxConnections,
  backlog ? null,
  socketUser ? "root",
  socketMode ? "0660",
  removeOnStop ? true,
  extraSocketConfig ? {},
}: let
  bounded = v: builtins.isInt v && v >= 1 && v <= 32;
  # `extraSocketConfig` may not set what the arguments above decide.
  reserved = [
    "Accept"
    "Backlog"
    "ListenStream"
    "MaxConnections"
    "RemoveOnStop"
    "SocketGroup"
    "SocketMode"
    "SocketUser"
  ];
  overridden = builtins.filter (key: extraSocketConfig ? ${key}) reserved;
in
  if !(builtins.isString listenStream && builtins.substring 0 1 listenStream == "/")
  then builtins.throw "mkFleetSocket: listenStream must be an absolute path"
  else if !(builtins.isString socketGroup && socketGroup != "")
  then builtins.throw "mkFleetSocket: socketGroup must be a non-empty string"
  else if !(bounded maxConnections)
  then builtins.throw "mkFleetSocket: maxConnections must be an integer from 1 to 32"
  else if !(bounded backlog)
  then builtins.throw "mkFleetSocket: backlog must be an integer from 1 to 32"
  else if !(builtins.isString socketMode && builtins.match "0[0-7]{2}0" socketMode != null)
  then builtins.throw "mkFleetSocket: socketMode must be a four-digit octal mode without world access"
  else if !(builtins.isBool removeOnStop)
  then builtins.throw "mkFleetSocket: removeOnStop must be a boolean"
  else if overridden != []
  then builtins.throw "mkFleetSocket: extraSocketConfig sets reserved keys: ${builtins.concatStringsSep ", " overridden}"
  else {
    inherit description;
    wantedBy = ["sockets.target"];
    listenStreams = [listenStream];
    socketConfig =
      extraSocketConfig
      // {
        Accept = true;
        SocketUser = socketUser;
        SocketGroup = socketGroup;
        SocketMode = socketMode;
        MaxConnections = maxConnections;
        Backlog = backlog;
        RemoveOnStop = removeOnStop;
      };
  }
