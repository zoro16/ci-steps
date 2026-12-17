run "applies" {
  command = apply

  assert {
    condition     = output.greeting == "hello ci-steps"
    error_message = "wrong greeting output"
  }
}
