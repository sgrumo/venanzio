defmodule Venanzio.Errors do
  @type reason ::
          :bad_request
          | :unauthorized
          | :forbidden
          | :not_found
          | :conflict
          | :unprocessable_entity
          | :internal_server_error

  @type t :: {:error, reason()}
  @type t(details) :: {:error, reason(), details}
end
