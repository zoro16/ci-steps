run "greets_by_name" {
  command = plan

  variables {
    name = "unit"
  }

  assert {
    condition     = terraform_data.greeting.input == "hello unit"
    error_message = "wrong greeting"
  }
}
