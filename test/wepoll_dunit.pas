unit wepoll_dunit;

{$C+}
{$B-}

interface

uses
  TestFramework,
  Winapi.Windows, Winapi.Winsock2, System.SysUtils,
  wepoll, wepoll_types, wepoll_err, wepoll_once, wepoll_tree,
  wepoll_queue, wepoll_port, wepoll_ts_tree;

const
  WaitMs = 2000;
  ProcessMs = 15000;
  Loopback = $7F000001;
  Token = UInt64($123456789ABCDEF0);

type
  TWepollTests = class(TTestCase)
  private
    Sockets: array of TSocket;
    procedure NetCheck(Ok: Boolean; const Op: string);
    function NewPort: THandle;
    function NewSocket(Kind: Integer): TSocket;
    function BoundSocket(Kind: Integer; out Addr: TSockAddrIn): TSocket;
    function Event(Mask: Cardinal; Data: UInt64): epoll_event;
    procedure Change(Op: Integer; S: TSocket; Mask: Cardinal; Data: UInt64);
    procedure ExpectEvent(Mask: Cardinal; Data: UInt64);
    procedure Empty(Timeout: Integer = 0);
    function StartWorker(Arg: Pointer): THandle;
    procedure Join(H: THandle);
    function StartWait: THandle;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
    procedure RunTest(TestResult: TTestResult); override;
  published
    procedure TestArguments;
    procedure TestControl;
    procedure TestTimeout;
    procedure TestOneShot;
    procedure TestUdp;
    procedure TestTcp;
    procedure TestBatch;
    procedure TestQueue;
    procedure TestTree;
    procedure TestErrno;
    procedure TestWake;
    procedure TestClose;
    procedure TestInit;
  end;

var
  Child: Boolean;

implementation

var
  // Общие данные только для основного и рабочего потока одного процесса.
  // Результат читается после WaitForSingleObject.
  Port: THandle;
  WorkerResult: Integer;
  WorkerData: UInt64;

procedure TWepollTests.SetUp;
begin
  inherited;
  if Child then Port := NewPort;
end;

procedure TWepollTests.TearDown;
var
  I, R: Integer;
begin
  try
    if not Child then Exit;
    R := 0;
    if Port <> 0 then R := epoll_close(Port);
    for I := High(Sockets) downto 0 do closesocket(Sockets[I]);
    // Не скрываем исходную ошибку проверки init ошибкой освободившегося порта.
    if Name <> 'TestInit' then CheckEquals(0, R, 'port cleanup');
  finally
    inherited;
  end;
end;

procedure TWepollTests.NetCheck(Ok: Boolean; const Op: string);
var
  Code: Integer;
begin
  if not Ok then
  begin
    Code := WSAGetLastError;
    raise Exception.CreateFmt('%s: WSA %d', [Op, Code]);
  end;
end;

function TWepollTests.NewPort: THandle;
begin
  Result := epoll_create1(0);
  Check(Result <> 0, 'epoll_create1');
end;

function TWepollTests.NewSocket(Kind: Integer): TSocket;
begin
  Result := socket(AF_INET, Kind, 0);
  NetCheck(Result <> INVALID_SOCKET, 'socket');
  SetLength(Sockets, Length(Sockets) + 1);
  Sockets[High(Sockets)] := Result;
end;

function TWepollTests.BoundSocket(Kind: Integer; out Addr: TSockAddrIn): TSocket;
var
  Len: Integer;
begin
  Result := NewSocket(Kind);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_addr.S_addr := htonl(Loopback);
  // Порт 0 позволяет запускать несколько копий теста одновременно.
  Len := SizeOf(Addr);
  NetCheck(bind(Result, TSockAddr(Addr), Len) = 0, 'bind');
  NetCheck(getsockname(Result, TSockAddr(Addr), Len) = 0, 'getsockname');
end;

function TWepollTests.Event(Mask: Cardinal; Data: UInt64): epoll_event;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.events := Mask;
  Result.data.u64 := Data;
end;

procedure TWepollTests.Change(Op: Integer; S: TSocket; Mask: Cardinal; Data: UInt64);
var
  E: epoll_event;
begin
  E := Event(Mask, Data);
  CheckEquals(0, epoll_ctl(Port, Op, S, @E), 'epoll_ctl ' + IntToStr(Op));
end;

procedure TWepollTests.ExpectEvent(Mask: Cardinal; Data: UInt64);
var
  E: epoll_event;
begin
  CheckEquals(1, epoll_wait(Port, @E, 1, WaitMs), 'epoll_wait');
  Check((E.events and Mask) = Mask, 'unexpected mask ' + IntToHex(E.events, 8));
  Check(E.data.u64 = Data, 'unexpected event data');
end;

procedure TWepollTests.Empty(Timeout: Integer);
var
  E: epoll_event;
begin
  CheckEquals(0, epoll_wait(Port, @E, 1, Timeout), 'expected no events');
end;

procedure TWepollTests.TestArguments;
var
  E: epoll_event;
  H: THandle;
begin
  CheckEquals(0, epoll_create(0), 'zero size');
  CheckEquals(EINVAL, wepoll_err.errno, 'errno size');
  CheckEquals(0, epoll_create1(1), 'invalid flags');
  CheckEquals(-1, epoll_wait(Port, nil, 1, 0), 'nil buffer');
  CheckEquals(-1, epoll_wait(Port, @E, 0, 0), 'zero count');
  CheckEquals(-1, epoll_wait(Port, @E, -1, 0), 'negative count');
  {$IFDEF WIN32}
  // На Win32 произведение не помещается в NativeUInt. На Win64 такой
  // запрос допустим арифметически, поэтому не выделяем гигабайты в тесте.
  CheckEquals(-1, epoll_wait(Port, @E, 268435457, 0), 'allocation overflow');
  CheckEquals(EINVAL, wepoll_err.errno, 'errno overflow');
  {$ENDIF}
  H := epoll_create(1);
  Check(H <> 0, 'epoll_create');
  CheckEquals(0, epoll_close(H), 'close');
  CheckEquals(-1, epoll_close(H), 'double close');
  CheckEquals(-1, epoll_wait(H, @E, 1, 0), 'closed port');
  CheckEquals(-1, epoll_close(INVALID_HANDLE_VALUE), 'invalid handle');
  CheckEquals(EBADF, wepoll_err.errno, 'errno invalid handle');
end;

procedure TWepollTests.TestControl;
var
  S: TSocket;
  A: TSockAddrIn;
  E: epoll_event;
begin
  S := BoundSocket(SOCK_DGRAM, A);
  E := Event(EPOLLOUT, Token);
  CheckEquals(-1, epoll_ctl(Port, 999, S, @E), 'unknown operation');
  CheckEquals(-1, epoll_ctl(Port, EPOLL_CTL_ADD, INVALID_SOCKET, @E), 'invalid socket');
  CheckEquals(-1, epoll_ctl(Port, EPOLL_CTL_ADD, S, nil), 'nil ADD');
  CheckEquals(EINVAL, wepoll_err.errno, 'errno nil ADD');
  // После неудачного ADD в дереве не должно оставаться записи.
  CheckEquals(-1, epoll_ctl(Port, EPOLL_CTL_MOD, S, @E), 'MOD absent');
  CheckEquals(ENOENT, wepoll_err.errno, 'errno absent');
  Change(EPOLL_CTL_ADD, S, EPOLLOUT, Token);
  CheckEquals(-1, epoll_ctl(Port, EPOLL_CTL_ADD, S, @E), 'duplicate ADD');
  CheckEquals(EEXIST, wepoll_err.errno, 'errno duplicate');
  CheckEquals(-1, epoll_ctl(Port, EPOLL_CTL_MOD, S, nil), 'nil MOD');
  CheckEquals(EINVAL, wepoll_err.errno, 'errno nil MOD');
  ExpectEvent(EPOLLOUT, Token);
  CheckEquals(0, epoll_ctl(Port, EPOLL_CTL_DEL, S, nil), 'DEL');
  CheckEquals(-1, epoll_ctl(Port, EPOLL_CTL_DEL, S, nil), 'double DEL');
  Empty;
  Change(EPOLL_CTL_ADD, S, EPOLLOUT, 42);
  ExpectEvent(EPOLLOUT, 42);
end;

procedure TWepollTests.TestTimeout;
var
  Start: UInt64;
begin
  Empty;
  Start := GetTickCount64;
  Empty(80);
  // Допуск учитывает дискретность системного таймера Windows.
  Check(GetTickCount64 - Start >= 55, 'timeout returned too early');
end;

procedure TWepollTests.TestOneShot;
var
  A: TSockAddrIn;
  S: TSocket;
  Mask: Cardinal;
begin
  S := BoundSocket(SOCK_DGRAM, A);
  Mask := Cardinal(EPOLLOUT or EPOLLONESHOT);
  Change(EPOLL_CTL_ADD, S, Mask, Token);
  ExpectEvent(EPOLLOUT, Token);
  Empty(30);
  // Сокет по-прежнему доступен для записи. Только MOD разрешает
  // следующее уведомление, уже с новым пользовательским значением.
  Change(EPOLL_CTL_MOD, S, Mask, 77);
  ExpectEvent(EPOLLOUT, 77);
  Empty(30);
end;

procedure TWepollTests.TestUdp;
var
  A: TSockAddrIn;
  Receiver, Sender: TSocket;
  B: Byte;
begin
  Receiver := BoundSocket(SOCK_DGRAM, A);
  Sender := NewSocket(SOCK_DGRAM);
  Change(EPOLL_CTL_ADD, Receiver, EPOLLIN, Token);
  Empty;
  B := 123;
  CheckEquals(1, sendto(Sender, B, 1, 0, PSockAddr(@A), SizeOf(A)), 'sendto');
  ExpectEvent(EPOLLIN, Token);
  // При обычной подписке непрочитанная датаграмма остаётся доступной.
  ExpectEvent(EPOLLIN, Token);
  B := 0;
  CheckEquals(1, recv(Receiver, B, 1, 0), 'recv');
  CheckEquals(123, B, 'payload');
  Empty(30);
  // Удаляем сокет с незавершённым запросом чтения и меняем подписку.
  CheckEquals(0, epoll_ctl(Port, EPOLL_CTL_DEL, Receiver, nil), 'cancel');
  Change(EPOLL_CTL_ADD, Receiver, EPOLLOUT, 99);
  ExpectEvent(EPOLLOUT, 99);
end;

procedure TWepollTests.TestTcp;
var
  A: TSockAddrIn;
  Listener, Client, Peer: TSocket;
  B: Byte;
begin
  Listener := BoundSocket(SOCK_STREAM, A);
  NetCheck(listen(Listener, 1) = 0, 'listen');
  Change(EPOLL_CTL_ADD, Listener, EPOLLIN, 1);
  Client := NewSocket(SOCK_STREAM);
  NetCheck(connect(Client, TSockAddr(A), SizeOf(A)) = 0, 'connect');
  ExpectEvent(EPOLLIN, 1);
  Peer := accept(Listener, nil, nil);
  NetCheck(Peer <> INVALID_SOCKET, 'accept');
  try
    CheckEquals(0, epoll_ctl(Port, EPOLL_CTL_DEL, Listener, nil), 'DEL listener');
    Change(EPOLL_CTL_ADD, Peer, EPOLLIN or EPOLLRDHUP, 2);
    B := 17;
    CheckEquals(1, send(Client, B, 1, 0), 'send');
    ExpectEvent(EPOLLIN, 2);
    B := 0;
    CheckEquals(1, recv(Peer, B, 1, 0), 'recv');
    CheckEquals(17, B, 'TCP payload');
    // Клиент завершил отправку. На второй стороне ожидаем EOF.
    NetCheck(shutdown(Client, SD_SEND) = 0, 'shutdown');
    ExpectEvent(EPOLLRDHUP, 2);
    CheckEquals(0, recv(Peer, B, 1, 0), 'TCP EOF');
    CheckEquals(0, epoll_ctl(Port, EPOLL_CTL_DEL, Peer, nil), 'DEL peer');
  finally
    closesocket(Peer);
  end;
end;

procedure TWepollTests.TestBatch;
const
  Count = 300;
var
  A: TSockAddrIn;
  Buffer: array[0..Count + 1] of epoll_event;
  Seen: array[1..Count] of Boolean;
  I, N, Total, Id: Integer;
  S: TSocket;
begin
  // 300 сокетов пересекают границы группы AFD (32) и стека IOCP (256).
  // Порядок уведомлений произвольный. Один вызов может вернуть лишь часть.
  FillChar(Seen, SizeOf(Seen), 0);
  for I := 1 to Count do
  begin
    S := BoundSocket(SOCK_DGRAM, A);
    Change(EPOLL_CTL_ADD, S, Cardinal(EPOLLOUT or EPOLLONESHOT), I);
  end;
  Buffer[0] := Event(0, Token);
  Buffer[Count + 1] := Event(0, Token);
  Total := 0;
  repeat
    N := epoll_wait(Port, @Buffer[1], Count, WaitMs);
    Check((N > 0) and (N <= Count - Total), 'invalid batch size ' + IntToStr(N));
    Check((Buffer[0].data.u64 = Token) and (Buffer[Count+1].data.u64 = Token),
      'buffer boundary overwritten');
    for I := 1 to N do
    begin
      Check((Buffer[I].data.u64 >= 1) and (Buffer[I].data.u64 <= Count), 'bad id');
      Id := Integer(Buffer[I].data.u64);
      Check(not Seen[Id], 'duplicate event ' + IntToStr(Id));
      CheckEquals(EPOLLOUT, Buffer[I].events, 'batch mask');
      Seen[Id] := True;
    end;
    Inc(Total, N);
  until Total = Count;
  Empty;
  for I := High(Sockets) downto 0 do
    CheckEquals(0, epoll_ctl(Port, EPOLL_CTL_DEL, Sockets[I], nil), 'batch DEL');
end;

procedure TWepollTests.TestQueue;
var
  Q: queue_t;
  A, B, C: queue_node_t;
begin
  queue_init(@Q);
  queue_node_init(@A);
  queue_node_init(@B);
  queue_node_init(@C);
  Check(queue_is_empty(@Q) and (queue_first(@Q) = nil), 'empty queue');
  queue_append(@Q, @A);
  queue_append(@Q, @B);
  queue_append(@Q, @C);
  queue_move_to_start(@Q, @C);
  queue_move_to_end(@Q, @A);
  // После перестановок порядок должен быть C, B, A.
  Check((queue_first(@Q) = @C) and (queue_last(@Q) = @A), 'queue ends');
  Check((B.prev = @C) and (B.next = @A), 'queue links');
  queue_remove(@B);
  Check((C.next = @A) and (A.prev = @C) and not queue_is_enqueued(@B), 'unlink');
  queue_remove(@C);
  queue_remove(@A);
  Check(queue_is_empty(@Q), 'queue not empty');
end;

procedure TWepollTests.TestTree;
const
  Count = 257;
var
  T: tree_t;
  Nodes: array[1..Count] of tree_node_t;
  Extra: tree_node_t;
  I, K, Visited: Integer;

  // Каждая ветвь красно-чёрного дерева должна иметь одинаковое число
  // чёрных узлов. Границы ключей заодно выявляют циклы и неверные повороты.
  function Height(P, Parent: ptree_node_t; Lo, Hi: NativeUInt): Integer;
  var
    L, R: Integer;
  begin
    if P = nil then Exit(1);
    Inc(Visited);
    Check((P.parent = Parent) and (P.key > Lo) and (P.key < Hi), 'tree links');
    if P.red and (Parent <> nil) then Check(not Parent.red, 'two red nodes');
    L := Height(P.left, P, Lo, P.key);
    R := Height(P.right, P, P.key, Hi);
    CheckEquals(L, R, 'black height');
    Result := L + Ord(not P.red);
  end;

  procedure Verify(Expected: Integer);
  begin
    Visited := 0;
    Check((T.root = nil) or not T.root.red, 'red root');
    Height(T.root, nil, 0, Count + 1);
    CheckEquals(Expected, Visited, 'node count');
  end;

begin
  tree_init(@T);
  FillChar(Nodes, SizeOf(Nodes), $55);
  for I := 1 to Count do
  begin
    tree_node_init(@Nodes[I]);
    with Nodes[I] do
      Check((left = nil) and (right = nil) and (parent = nil) and
        (key = 0) and not red, 'tree_node_init');
    CheckEquals(0, tree_add(@T, @Nodes[I], I), 'tree_add');
    Verify(I);
  end;
  tree_node_init(@Extra);
  CheckEquals(-1, tree_add(@T, @Extra, 1), 'duplicate key');
  for I := 1 to Count do
  begin
    // Взаимно простые 73 и 257 задают воспроизводимую перестановку.
    K := (I * 73) mod Count + 1;
    Check(tree_find(@T, K) = @Nodes[K], 'tree_find');
    tree_del(@T, @Nodes[K]);
    Check(tree_find(@T, K) = nil, 'deleted key');
    Verify(Count - I);
  end;
end;

function Worker(Arg: Pointer): Integer;
var
  E: epoll_event;
begin
  if Arg = nil then
  begin
    WorkerResult := epoll_wait(Port, @E, 1, -1);
    if WorkerResult = 1 then WorkerData := E.data.u64;
  end
  else
  begin
    epoll_close(INVALID_HANDLE_VALUE);
    WorkerResult := wepoll_err.errno;
  end;
  Result := 0;
end;

function TWepollTests.StartWorker(Arg: Pointer): THandle;
var
  Id: Cardinal;
begin
  WorkerResult := -999;
  WorkerData := 0;
  Result := BeginThread(nil, 0, @Worker, Arg, 0, Id);
  Check(Result <> 0, 'BeginThread');
end;

procedure TWepollTests.Join(H: THandle);
begin
  try
    CheckEquals(WAIT_OBJECT_0, WaitForSingleObject(H, WaitMs), 'worker timeout');
  finally
    CloseHandle(H);
  end;
end;

procedure TWepollTests.TestErrno;
begin
  CheckEquals(0, epoll_create(-1), 'invalid size');
  CheckEquals(EINVAL, wepoll_err.errno, 'main errno before');
  Join(StartWorker(@Port));
  CheckEquals(EBADF, WorkerResult, 'worker errno');
  CheckEquals(EINVAL, wepoll_err.errno, 'main errno after');
end;

function TWepollTests.StartWait: THandle;
var
  Node: pts_tree_node_t;
  P: pport_state_t;
  Started: UInt64;
  Active: Boolean;
begin
  // Не полагаемся на случайную задержку. Проверяем под блокировкой,
  // что второй поток действительно вошёл в ожидание на этом порту.
  Result := StartWorker(nil);
  Node := ts_tree_find_and_ref(@epoll__handle_tree, Port);
  Check(Node <> nil, 'port lookup');
  try
    P := port_state_from_handle_tree_node(Node);
    Started := GetTickCount64;
    repeat
      EnterCriticalSection(P.lock);
      try
        Active := P.active_poll_count > 0;
      finally
        LeaveCriticalSection(P.lock);
      end;
      if Active then Break;
      Check(GetTickCount64 - Started < WaitMs, 'wait did not start');
      Sleep(1);
    until False;
  finally
    // Свою ссылку освобождаем до epoll_close, иначе он будет ждать нас.
    ts_tree_node_unref(Node);
  end;
end;

procedure TWepollTests.TestWake;
var
  H: THandle;
  A: TSockAddrIn;
  S: TSocket;
begin
  S := BoundSocket(SOCK_DGRAM, A);
  H := StartWait;
  Change(EPOLL_CTL_ADD, S, EPOLLOUT, Token);
  Join(H);
  CheckEquals(1, WorkerResult, 'wake after ADD');
  Check(WorkerData = Token, 'worker data');
end;

procedure TWepollTests.TestClose;
var
  H: THandle;
  I: Integer;
begin
  for I := 1 to 50 do
  begin
    H := StartWait;
    CheckEquals(0, epoll_close(Port), 'concurrent close');
    Port := 0;
    Join(H);
    CheckEquals(-1, WorkerResult, 'wait after close');
    if I < 50 then Port := NewPort;
  end;
end;

procedure TWepollTests.TestInit;
var
  E: epoll_event;
begin
  // Автоматическая инициализация модуля уже состоялась, порт открыт.
  // Явный init не должен терять ранее зарегистрированные дескрипторы.
  CheckEquals(0, wepoll_once.init, 'init');
  CheckEquals(0, wepoll_once.init, 'second init');
  CheckEquals(0, epoll_wait(Port, @E, 1, 0), 'existing port after init');
end;

function Isolated(const Name: string): Boolean;
var
  SI: TStartupInfo;
  PI: TProcessInformation;
  Cmd: string;
  Code: DWORD;
begin
  Result := False;
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  Cmd := '"' + ParamStr(0) + '" --child ' + Name;
  Flush(Output);
  if not CreateProcess(nil, PChar(Cmd), nil, nil, True, 0, nil, nil, SI, PI) then
    RaiseLastOSError;
  try
    if WaitForSingleObject(PI.hProcess, ProcessMs) <> WAIT_OBJECT_0 then
    begin
      // Завершаем только дочерний процесс текущего сценария.
      TerminateProcess(PI.hProcess, 1);
      WaitForSingleObject(PI.hProcess, WaitMs);
      Writeln('  timeout: ', Name);
      Exit;
    end;
    if not GetExitCodeProcess(PI.hProcess, Code) then RaiseLastOSError;
    Result := Code = 0;
    if Code > 1 then Writeln('  process exit: ', Code);
  finally
    CloseHandle(PI.hThread);
    CloseHandle(PI.hProcess);
  end;
end;

// Родитель отвечает за тайм-аут. В дочернем процессе DUnit сам вызывает
// опубликованный метод и обрабатывает проверки, исключения и очистку.
procedure TWepollTests.RunTest(TestResult: TTestResult);
begin
  if Child then inherited RunTest(TestResult)
  else Check(Isolated(Name), Name + ' failed in child process');
end;

end.