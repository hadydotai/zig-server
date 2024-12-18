# Build and run

```sh
zig build run
```

# Generate RSA keys

```sh
openssl genrsa -out private.pem 2048
cd src
openssl rsa -in ../private.pem -outform PEM -pubout -out public.pem
```
