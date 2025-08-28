# Build and run

```sh
zig build run
```

# Generate RSA keys

```sh
openssl genrsa -out private.pem 2048
openssl rsa -in private.pem -outform PEM -pubout -out src/public.pem
```
