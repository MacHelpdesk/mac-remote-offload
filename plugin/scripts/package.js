// package.js — is a file inside a file package?
//
//   printf '%s\n' PATH... | osascript -l JavaScript package.js
//
// Reads one path per line from stdin and prints "yes<TAB>PATH" when the path or one of its
// parent folders is a file package (a Final Cut library, a Photos library, an app), else
// "no<TAB>PATH". Only reads. remote-offload.sh treats a path with no answer as "yes".
ObjC.import('Foundation');
ObjC.import('AppKit');

function run() {
  var data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
  var text = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding)) || '';
  var seen = {}, out = [];
  text.split('\n').forEach(function (path) {
    if (path === '') { return; }
    var p = path, found = false;
    while (p !== '/' && p !== '') {
      if (!(p in seen)) { seen[p] = $.NSWorkspace.sharedWorkspace.isFilePackageAtPath(p) ? true : false; }
      if (seen[p]) { found = true; break; }
      p = ObjC.unwrap($(p).stringByDeletingLastPathComponent);
    }
    out.push((found ? 'yes' : 'no') + '\t' + path);
  });
  return out.join('\n');
}
