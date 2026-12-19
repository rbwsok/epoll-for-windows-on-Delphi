unit wepoll_once;

interface

uses Winapi.Windows;

var
//  init__done: Boolean;
  init__once: INIT_ONCE; // INIT_ONCE_STATIC_INIT;

function init: Integer;

implementation

uses wepoll_ws, wepoll_reflock, wepoll;

function init__once_callback(once: PINIT_ONCE; parameter, context: Pointer): BOOL; stdcall;
begin
  if ws_global_init < 0 then
    Exit(False);

  if reflock_global_init < 0 then
    Exit(False);

  if epoll_global_init < 0 then
    Exit(False);

  Result := True;
end;

function init: Integer;
begin
  if not InitOnceExecuteOnce(init__once, @init__once_callback, nil, nil) then
    exit(-1);

  result := 0;
end;

end.
