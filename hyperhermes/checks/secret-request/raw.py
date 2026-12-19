"""One raw request on a vault broker socket, from this process (whatever uid runs it).

usage: raw.py <socket> <json request>     prints the JSON reply
"""
import socket
import sys

s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
s.sendall(sys.argv[2].encode() + b"\n")
s.shutdown(socket.SHUT_WR)
data = b""
while chunk := s.recv(65536):
    data += chunk
print(data.decode())
