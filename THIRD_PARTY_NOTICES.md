# Third-Party Notices

LOFT — Built by BURGESS1977™

LOFT uses only Apple system frameworks and ships one third-party program. It needs no other
software: mounting uses rclone's built-in NFS server and the NFS client built into macOS.

## rclone (bundled)

LOFT.app contains an unmodified official `rclone` binary (v1.76.0, macOS arm64) at
`Contents/Helpers/rclone`, taken from the official GitHub release and verified against its
`SHA256SUMS`. The license below is the `COPYING` file of the same release tag, reproduced verbatim.
Project: https://rclone.org — Source: https://github.com/rclone/rclone

```
Copyright (C) 2012 by Nick Craig-Wood http://www.craig-wood.com/nick/

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

The rclone binary statically includes Go modules under their own open-source licenses.
Their notices are listed in the rclone source repository.
