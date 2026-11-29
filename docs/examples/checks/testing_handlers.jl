# The example is itself a test file: its test sets ran when it was loaded.
@test isdefined(example, :rename_user)
@test example.app isa Facil.Router
@test body(Facil.test_response(example.app, "GET", "/health")) == "ok"
