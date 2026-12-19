program WepollDUnit;

{$APPTYPE CONSOLE}
{$C+}
{$B-}

{
  Проверка wepoll для Delphi под Windows. Используется классический DUnit из Delphi.
  Сборка из каталога с исходниками в PowerShell:
    mkdir Win32,Win64
    dcc32 -B -Q -N0Win32 -EWin32 WepollDUnit.dpr
    dcc64 -B -Q -N0Win64 -EWin64 WepollDUnit.dpr
    .\Win32\WepollDUnit.exe
    .\Win64\WepollDUnit.exe

  Без параметров выполняются все сценарии. Для одного сценария укажите
  его имя, например WepollDUnit.exe TestOneShot. Имена соответствуют методам published.
  Код возврата 0 означает успех, 1 означает сбой теста, 2 — неверные параметры.
  Используются только локальные адреса 127.0.0.1 и свободные порты ОС.
  Каждый сценарий получает отдельный процесс, включая тест повторного init.
  Это также ограничивает время ожидания при ошибке в блокировках.
}

uses
  Winapi.Windows, System.SysUtils, TestFramework, TextTestRunner,
  wepoll_dunit in 'wepoll_dunit.pas';

procedure Main;
var
  R: TTestResult;
  Selected: ITest;
  Method: string;
begin
  Child := (ParamCount = 2) and (ParamStr(1) = '--child');
  if Child then Method := ParamStr(2) else Method := ParamStr(1);
  if ParamCount = 0 then
  begin
    RegisterTest(TWepollTests.Suite);
    R := TextTestRunner.RunRegisteredTests(rxbContinue);
  end
  else
  begin
    if ((ParamCount <> 1) and not Child) or
       (Copy(Method, 1, 4) <> 'Test') or (TWepollTests.MethodAddress(Method) = nil) then
    begin
      Writeln('Usage: WepollDUnit.exe [TestOneShot | TestUdp | ...]');
      ExitCode := 2;
      Exit;
    end;
    Selected := TWepollTests.Create(Method);
    if Child then R := TestFramework.RunTest(Selected, [])
    else R := TextTestRunner.RunTest(Selected, rxbContinue);
  end;
  try
    if Child and (R.FailureCount > 0) then Writeln(Method, ': ', R.Failures[0].ThrownExceptionMessage);
    if Child and (R.ErrorCount > 0) then Writeln(Method, ': ', R.Errors[0].ThrownExceptionMessage);
    if not R.WasSuccessful or (R.RunCount = 0) then ExitCode := 1;
  finally
    R.Free;
  end;
end;

begin
  SetErrorMode(SEM_FAILCRITICALERRORS or SEM_NOGPFAULTERRORBOX);
  try
    Main;
  except
    on E: Exception do
    begin
      Writeln('  ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
