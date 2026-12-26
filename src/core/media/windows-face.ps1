# Built-in Windows face detector (Windows.Media.FaceAnalysis). Used only by windows-face.cjs. Reads images from stdin, writes one result line per image.
# Input: int32 width, int32 height (little endian), then width*height bytes of Gray8. Output: "ready", then "faces x,y,w,h x,y,w,h ...".
$ErrorActionPreference = 'Stop'
try {
  Add-Type -AssemblyName System.Runtime.WindowsRuntime
  $null = [Windows.Media.FaceAnalysis.FaceDetector, Windows.Media.FaceAnalysis, ContentType = WindowsRuntime]
  $null = [Windows.Graphics.Imaging.SoftwareBitmap, Windows.Graphics.Imaging, ContentType = WindowsRuntime]
  if (-not [Windows.Media.FaceAnalysis.FaceDetector]::IsSupported) { exit 3 }
  $asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
  $create = $asTask.MakeGenericMethod([Windows.Media.FaceAnalysis.FaceDetector]).Invoke($null, @([Windows.Media.FaceAnalysis.FaceDetector]::CreateAsync()))
  $create.Wait(); $detector = $create.Result
  $detect = $asTask.MakeGenericMethod([System.Collections.Generic.IList[Windows.Media.FaceAnalysis.DetectedFace]])
  $stdin = [Console]::OpenStandardInput(); $header = New-Object byte[] 8
  function Read-Exactly([byte[]]$buffer) {
    $offset = 0
    while ($offset -lt $buffer.Length) { $count = $stdin.Read($buffer, $offset, $buffer.Length - $offset); if ($count -le 0) { return $false }; $offset += $count }
    return $true
  }
  [Console]::Out.WriteLine('ready'); [Console]::Out.Flush()
  while (Read-Exactly $header) {
    $width = [BitConverter]::ToInt32($header, 0); $height = [BitConverter]::ToInt32($header, 4)
    if ($width -lt 1 -or $height -lt 1 -or $width -gt 2048 -or $height -gt 2048) { exit 4 }
    $pixels = New-Object byte[] ($width * $height)
    if (-not (Read-Exactly $pixels)) { exit 0 }
    $bitmap = [Windows.Graphics.Imaging.SoftwareBitmap]::CreateCopyFromBuffer([System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions]::AsBuffer($pixels), [Windows.Graphics.Imaging.BitmapPixelFormat]::Gray8, $width, $height)
    $task = $detect.Invoke($null, @($detector.DetectFacesAsync($bitmap))); $task.Wait()
    $boxes = @($task.Result | ForEach-Object { "$($_.FaceBox.X),$($_.FaceBox.Y),$($_.FaceBox.Width),$($_.FaceBox.Height)" }) -join ' '
    [Console]::Out.WriteLine("faces $boxes"); [Console]::Out.Flush(); $bitmap.Dispose()
  }
  exit 0
} catch { [Console]::Error.WriteLine($_.Exception.Message); exit 5 }
